#!/usr/bin/env python3
"""Write the .DS_Store that lays out a mounted disk image's Finder window.

Finder keeps a folder's window settings in its .DS_Store: the window's size,
icon view with no toolbar, the background picture and where each icon sits.
Writing the file here, rather than asking Finder to arrange the window, needs
no permission to control Finder and works on a machine nobody is logged in to.

    make_dsstore.py /Volumes/Name --window 640x400 --icon-size 128 \\
        --background .background/background.tiff "Name.app=170,190" "Applications=470,190"

Positions are icon centres, in points from the window's top left.

The file is a B-tree of records kept in a "buddy" allocator; the background
picture is referred to by a classic alias record. Both formats are described in
Mark Mentovai's and Wim Lewis's notes on .DS_Store and in Apple's Alias Manager
documentation.
"""

import argparse
import os
import plistlib
import struct

MAC_EPOCH_OFFSET = 2082844800  # seconds from 1904 to 1970


# --- Records ----------------------------------------------------------------

def record(name, code, kind, value):
    """One record: a file name, a four-letter field code, a type and its data."""
    out = struct.pack('>I', len(name.encode('utf-16be')) // 2) + name.encode('utf-16be')
    out += code.encode('ascii') + kind.encode('ascii')
    if kind == 'blob':
        out += struct.pack('>I', len(value)) + value
    elif kind in ('long', 'shor'):
        out += struct.pack('>I', value)
    elif kind == 'bool':
        out += struct.pack('>?', value)
    elif kind == 'type':
        out += value.encode('ascii')
    else:
        raise ValueError(kind)
    return out


def sort_key(rec):
    name, code = rec[0], rec[1]
    return (name.lower(), code)


# --- Alias record for the background picture --------------------------------

def pascal(text, size):
    data = text.encode('mac_roman', 'replace')[:size - 1]
    return bytes([len(data)]) + data + b'\0' * (size - 1 - len(data))


def alias(volume_path, relative):
    """A version 2 alias record for volume_path/relative."""
    target = os.path.join(volume_path, relative)
    parent = os.path.dirname(target)
    volume_name = os.path.basename(volume_path.rstrip('/'))
    file_name = os.path.basename(target)
    parent_name = os.path.basename(parent)
    volume_stat, parent_stat, file_stat = os.stat(volume_path), os.stat(parent), os.stat(target)

    def mac_date(st):
        return int(getattr(st, 'st_birthtime', st.st_mtime)) + MAC_EPOCH_OFFSET

    head = b'\0\0\0\0'                            # application
    body = struct.pack('>HH', 2, 0)               # version 2, a file
    body += pascal(volume_name, 28)
    body += struct.pack('>I', mac_date(volume_stat))
    body += b'H+' + struct.pack('>H', 5)          # HFS+, ejectable disk
    body += struct.pack('>I', parent_stat.st_ino)  # on HFS+ the inode is the catalog ID
    body += pascal(file_name, 64)
    body += struct.pack('>II', file_stat.st_ino, mac_date(file_stat))
    body += b'\0\0\0\0' + b'\0\0\0\0'              # creator, type
    body += struct.pack('>hh', -1, -1)            # levels from and to
    body += struct.pack('>I', 0) + b'\0\0' + b'\0' * 10

    def tag(number, data):
        out = struct.pack('>HH', number, len(data)) + data
        return out + (b'\0' if len(data) % 2 else b'')

    def unicode(text):
        return struct.pack('>H', len(text.encode('utf-16be')) // 2) + text.encode('utf-16be')

    extra = tag(0, parent_name.encode('mac_roman', 'replace'))
    extra += tag(1, struct.pack('>I', parent_stat.st_ino))
    extra += tag(2, (volume_name + ':' + relative.replace('/', ':')).encode('mac_roman', 'replace'))
    extra += tag(14, unicode(file_name))
    extra += tag(15, unicode(volume_name))
    extra += tag(18, ('/' + relative).encode('utf-8'))
    extra += tag(19, volume_path.rstrip('/').encode('utf-8'))
    extra += struct.pack('>hH', -1, 0)

    size = len(head) + 2 + len(body) + len(extra)
    return head + struct.pack('>H', size) + body + extra


# --- The buddy allocator ----------------------------------------------------

class Allocator:
    """Hands out blocks the way the format expects: power-of-two sizes of at
    least 32 bytes, each aligned to its size, split from a 2 GB space."""

    def __init__(self):
        self.free = [[] for _ in range(32)]
        self.free[31] = [0]

    def allocate(self, size):
        width = max(5, (size - 1).bit_length())
        i = width
        while not self.free[i]:
            i += 1
        offset = self.free[i].pop(0)
        while i > width:
            i -= 1
            self.free[i].append(offset + (1 << i))
            self.free[i].sort()
        return offset, width


def write_store(path, records, page_size=0x1000):
    records = sorted(records, key=sort_key)
    leaf = struct.pack('>II', 0, len(records)) + b''.join(record(*r) for r in records)
    if len(leaf) > page_size:
        raise ValueError('too many records for one page')

    space = Allocator()
    header_offset, _ = space.allocate(32)          # the file header's own block
    assert header_offset == 0
    dsdb_offset, dsdb_width = space.allocate(20)
    leaf_offset, leaf_width = space.allocate(page_size)
    root_offset, root_width = space.allocate(2048)

    # Blocks by number: 0 the root block, 1 the tree's header, 2 its one leaf.
    addresses = [root_offset | root_width, dsdb_offset | dsdb_width, leaf_offset | leaf_width]
    dsdb = struct.pack('>IIIII', 2, 0, len(records), 1, page_size)

    root = struct.pack('>II', len(addresses), 0)
    root += struct.pack('>%dI' % len(addresses), *addresses)
    root += b'\0' * 4 * (256 - len(addresses) % 256)
    root += struct.pack('>I', 1) + bytes([4]) + b'DSDB' + struct.pack('>I', 1)
    for free in space.free:
        root += struct.pack('>I', len(free)) + b''.join(struct.pack('>I', f) for f in free)
    assert len(root) <= 1 << root_width

    end = max(root_offset + (1 << root_width), leaf_offset + (1 << leaf_width))
    data = bytearray(end)
    data[0:16] = b'Bud1' + struct.pack('>III', root_offset, 1 << root_width, root_offset)
    data[dsdb_offset:dsdb_offset + len(dsdb)] = dsdb
    data[leaf_offset:leaf_offset + len(leaf)] = leaf
    data[root_offset:root_offset + len(root)] = root
    # Every offset counts from just after this first word.
    with open(path, 'wb') as f:
        f.write(struct.pack('>I', 1) + bytes(data))


# --- Putting it together ----------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('volume')
    parser.add_argument('--window', default='640x400', help='content size in points, WxH')
    parser.add_argument('--origin', default='200,120', help="window's position on screen")
    parser.add_argument('--icon-size', type=float, default=128)
    parser.add_argument('--text-size', type=float, default=13)
    parser.add_argument('--background', help='picture, relative to the volume')
    parser.add_argument('--color', default='1,1,1', help='fill behind the picture, r,g,b from 0 to 1')
    parser.add_argument('items', nargs='*', help='"name=x,y", icon centres')
    args = parser.parse_intermixed_args()

    width, height = (int(v) for v in args.window.split('x'))
    x, y = (int(v) for v in args.origin.split(','))

    bwsp = {
        'WindowBounds': '{{%d, %d}, {%d, %d}}' % (x, y, width, height),
        'ShowToolbar': False, 'ShowStatusBar': False, 'ShowPathbar': False,
        'ShowSidebar': False, 'ContainerShowSidebar': False, 'ShowTabView': False,
        'PreviewPaneVisibility': False, 'SidebarWidth': 180,
    }
    icvp = {
        'viewOptionsVersion': 1, 'arrangeBy': 'none',
        'iconSize': args.icon_size, 'textSize': args.text_size,
        'labelOnBottom': True, 'showItemInfo': False, 'showIconPreview': True,
        'gridSpacing': 100.0, 'gridOffsetX': 0.0, 'gridOffsetY': 0.0,
        'scrollPositionX': 0.0, 'scrollPositionY': 0.0,
        'backgroundType': 0,
    }
    for key, value in zip(('Red', 'Green', 'Blue'), args.color.split(',')):
        icvp['backgroundColor' + key] = float(value)
    if args.background:
        icvp['backgroundType'] = 2
        icvp['backgroundImageAlias'] = alias(args.volume, args.background)

    records = [
        ('.', 'bwsp', 'blob', plistlib.dumps(bwsp, fmt=plistlib.FMT_BINARY)),
        ('.', 'icvp', 'blob', plistlib.dumps(icvp, fmt=plistlib.FMT_BINARY)),
        ('.', 'vSrn', 'long', 1),
        ('.', 'vstl', 'type', 'icnv'),
    ]
    for item in args.items:
        name, position = item.rsplit('=', 1)
        ix, iy = (int(v) for v in position.split(','))
        if not os.path.lexists(os.path.join(args.volume, name)):
            parser.error('no %s on the volume' % name)
        records.append((name, 'Iloc', 'blob', struct.pack('>II', ix, iy) + b'\xff' * 6 + b'\0\0'))

    write_store(os.path.join(args.volume, '.DS_Store'), records)


if __name__ == '__main__':
    main()

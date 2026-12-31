import Foundation
import Testing
@testable import RawDecode

/// Why a raw can't be edited, as the loupe says it.
@Suite struct CantEditTests {
    @Test func libRawErrorsGetAReason() {
        #expect(RawDecodeError.libraw(code: -2, message: "").reasonCantEdit == "Its raw format isn't supported yet.")
        #expect(RawDecodeError.libraw(code: -100009, message: "Input/output error").reasonCantEdit
                == "The file looks damaged or incomplete.")
        #expect(RawDecodeError.libraw(code: -1, message: "only Bayer and X-Trans raw files are supported")
                    .reasonCantEdit?.contains("Bayer") == true)
        #expect(RawDecodeError.libraw(code: -42, message: "odd").reasonCantEdit?.contains("odd") == true)
    }

    @Test func aFileThatCantBeReadIsNotTheRawsFault() {
        let error = RawDecodeError.unreadable(URL(fileURLWithPath: "/nowhere.NEF"), CocoaError(.fileNoSuchFile))
        #expect(error.reasonCantEdit == nil)
    }

    @Test func garbageFailsWithAReason() throws {
        let data = Data("not a raw file at all".utf8)
        do {
            _ = try RawDecoder.sensorData(data)
            Issue.record("decoded garbage")
        } catch let error as RawDecodeError {
            #expect(error.reasonCantEdit != nil, "\(error)")
        }
    }
}

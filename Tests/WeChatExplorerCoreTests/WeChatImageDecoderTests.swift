import Foundation
import Testing
@testable import WeChatExplorerCore

@Suite("WeChatImageDecoder Tests")
struct WeChatImageDecoderTests {
    private static func makeSyntheticJPEG() -> Data {
        var data = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
        data.append(Data((0..<128).map { UInt8($0 & 0xFF) }))
        data.append(contentsOf: [0xFF, 0xD9])
        return data
    }

    @Test("Round-trip V2 AES-128-ECB + raw + XOR format")
    func decodeV2() throws {
        let jpeg = Self.makeSyntheticJPEG()
        let key = Data("1234567890abcdef".utf8)
        let encoded = try WeChatImageDecoder.encodeHybrid(
            plaintext: jpeg,
            magic: WeChatImageDecoder.v2Magic,
            aesKey: key,
            aesSize: 48,
            xorSize: 32,
            xorKey: 0x5A
        )
        #expect(WeChatImageDecoder.isV2(encoded))

        let decodedWithKey = try WeChatImageDecoder.decode(encoded, v2AESKey: key, xorKey: 0x5A)
        #expect(decodedWithKey.fileExtension == "jpg")
        #expect(decodedWithKey.data == jpeg)

        // Also test automatic XOR inference from JPEG EOI marker (FF D9)
        let decodedInferred = try WeChatImageDecoder.decode(encoded, v2AESKey: key, xorKey: nil)
        #expect(decodedInferred.data == jpeg)
    }

    @Test("Round-trip V1 format with fixed key")
    func decodeV1() throws {
        let jpeg = Self.makeSyntheticJPEG()
        let encoded = try WeChatImageDecoder.encodeHybrid(
            plaintext: jpeg,
            magic: WeChatImageDecoder.v1Magic,
            aesKey: WeChatImageDecoder.v1AESKey,
            aesSize: 32,
            xorSize: 16,
            xorKey: 0x88
        )
        #expect(WeChatImageDecoder.isV1(encoded))
        let decoded = try WeChatImageDecoder.decode(encoded)
        #expect(decoded.fileExtension == "jpg")
        #expect(decoded.data == jpeg)
    }

    @Test("Decodes legacy single-byte XOR PNG")
    func decodeLegacyXOR() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
        let xorEncoded = Data(png.map { $0 ^ 0x37 })
        let decoded = try WeChatImageDecoder.decode(xorEncoded)
        #expect(decoded.fileExtension == "png")
        #expect(decoded.data == png)
    }

    @Test("Passes through plaintext JPEG directly")
    func passthroughPlaintext() throws {
        let jpeg = Self.makeSyntheticJPEG()
        let decoded = try WeChatImageDecoder.decode(jpeg)
        #expect(decoded.fileExtension == "jpg")
        #expect(decoded.data == jpeg)
    }
}

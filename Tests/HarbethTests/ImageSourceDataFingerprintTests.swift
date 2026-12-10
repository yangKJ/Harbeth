//
//  ImageSourceDataFingerprintTests.swift
//  HarbethTests
//
//  Created by Condy on 2026/12/10.
//

import Foundation
import XCTest
@testable import Harbeth

/// 覆盖 Data 来源指纹的字节身份与请求内 checksum 复用合同。
final class ImageSourceDataFingerprintTests: XCTestCase {
    func testDataChecksumPreservesEstablishedIdentityForEmptyAndBytes() {
        let empty = Data()
        let bytes = Data([0, 1, 2, 3, 255])

        XCTAssertEqual(empty.resolutionChecksum, ImageContentHasher().value)

        var expected = ImageContentHasher()
        for byte in bytes { expected.combine(byte) }
        XCTAssertEqual(bytes.resolutionChecksum, expected.value)
        XCTAssertTrue(ImageSource.data(bytes).resolutionFingerprint.contains("bytes=5|checksum=\(expected.value)"))
    }

    func testDataSliceUsesOnlyVisibleBytes() {
        let source = Data([9, 8, 7, 6, 5])
        let slice = source[1..<4]

        XCTAssertEqual(slice.resolutionChecksum, Data([8, 7, 6]).resolutionChecksum)
        XCTAssertNotEqual(slice.resolutionChecksum, source.resolutionChecksum)
    }

    func testResolutionFingerprintCanReuseInjectedDataChecksumForDataAndAsset() {
        let data = Data([1, 2, 3])
        let asset = ImageAsset(storage: .data(data))
        var calls = 0
        let checksum: (Data) -> UInt64 = { value in
            calls += 1
            return value.resolutionChecksum
        }

        let dataFingerprint = ImageSource.data(data).resolutionFingerprint(checksum: checksum)
        let assetFingerprint = ImageSource.asset(asset).resolutionFingerprint(checksum: checksum)

        XCTAssertTrue(dataFingerprint.contains("checksum=\(data.resolutionChecksum)"))
        XCTAssertTrue(assetFingerprint.contains("checksum=\(data.resolutionChecksum)"))
        XCTAssertEqual(calls, 2)
    }
}

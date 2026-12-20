import Foundation
import Metal
import XCTest
@testable import MacLinkCore

final class Codec4EncoderTests: XCTestCase {
    func testRCTAndInverseOnEdgeColorsAndRandomPixels() {
        let edges: [(bgr: [UInt8], yCbCr: [Int16])] = [
            ([0, 0, 0], [0, 0, 0]),
            ([255, 255, 255], [255, 0, 0]),
            ([0, 0, 255], [63, 0, 255]),
            ([0, 255, 0], [127, -255, -255]),
            ([255, 0, 0], [63, 255, 0]),
            ([255, 255, 0], [191, 0, -255]),
            ([255, 0, 255], [127, 255, 255]),
            ([0, 255, 255], [191, -255, 0]),
            ([0, 1, 0], [0, -1, -1]),
        ]
        for (pixel, expected) in edges {
            let color = Codec4CPUReference.rct(b: pixel[0], g: pixel[1], r: pixel[2])
            XCTAssertEqual([color.y, color.cb, color.cr], expected)
            let restored = Codec4CPUReference.inverseRCT(y: color.y, cb: color.cb, cr: color.cr)
            XCTAssertEqual([restored.b, restored.g, restored.r], pixel)
        }
        var random = Bytes()
        for _ in 0..<1024 {
            let b = random.next(), g = random.next(), r = random.next()
            let color = Codec4CPUReference.rct(b: b, g: g, r: r)
            let restored = Codec4CPUReference.inverseRCT(y: color.y, cb: color.cb, cr: color.cr)
            XCTAssertEqual([restored.b, restored.g, restored.r], [b, g, r])
        }
    }

    func testLosslessWaveletReconstructsConstantGradientCheckerboardAndNoise() {
        var random = Bytes()
        let tiles = [
            makeBGRA(width: 8, height: 8) { _, _ in (0, 255, 13) },
            makeBGRA(width: 8, height: 8) { x, y in (UInt8(x * 31), UInt8(y * 29), UInt8(12 * (x + y))) },
            makeBGRA(width: 8, height: 8) { x, y in
                (x + y).isMultiple(of: 2) ? (255, 0, 255) : (0, 255, 0)
            },
            makeBGRA(width: 8, height: 8) { _, _ in (random.next(), random.next(), random.next()) },
        ]
        for original in tiles {
            let tile = Codec4CPUReference.encodeBGRA8Tile(original, quantTable: .lossless)
            let planes = (0..<3).map { plane in
                Codec4CPUReference.inverseHaar(Array(tile.coefficients[(plane * 64)..<((plane + 1) * 64)]))
            }
            var restored = original // Codec 4 doesn't carry alpha; retain the original A bytes.
            for i in 0..<64 {
                let color = Codec4CPUReference.inverseRCT(y: planes[0][i], cb: planes[1][i], cr: planes[2][i])
                restored[4 * i] = color.b
                restored[4 * i + 1] = color.g
                restored[4 * i + 2] = color.r
            }
            XCTAssertEqual(restored, original)
        }

        let solid = Codec4CPUReference.encodeBGRA8Tile(tiles[0], quantTable: .lossless)
        XCTAssertEqual(solid.trailingZeros, [63, 63, 63])
        XCTAssertEqual([solid.coefficients[0], solid.coefficients[64], solid.coefficients[128]], [8320, -16320, -15488])
    }

    func testHaarBandLayoutForTopRightImpulse() {
        var samples = Array(repeating: Int16(0), count: 64)
        samples[7] = 128
        // At each level the impulse is in the top/right quadrant. DisplayLink puts
        // HL (horizontal) first, LH (vertical) second, and uses quadrant-major order at Level 1.
        var expected = Array(repeating: Int16(0), count: 64)
        for i in [0, 2, 9, 37] { expected[i] = 128 }
        for i in [1, 3, 5, 13, 21, 53] { expected[i] = -128 }
        XCTAssertEqual(Codec4CPUReference.forwardHaar(samples), expected)
        XCTAssertEqual(Codec4CPUReference.inverseHaar(expected), samples)
    }

    func testTenQuantizationBandsRoundBothSignsAndUploadAllDivisors() {
        let luma = (1...10).map { UInt16($0) }
        let chroma = Array(luma.reversed())
        let table = Codec4QuantTable(tableId: 3, lumaQ: luma, chromaQ: chroma)
        let bands = (0..<64).map { i in
            switch i {
            case 0...3: return i
            case 4...15: return 3 + i / 4
            default: return 6 + i / 16
            }
        }
        XCTAssertEqual(Codec4QuantTable.bandByCoefficient, bands)
        for (isLuma, q) in [(true, luma), (false, chroma)] {
            for sign in [-1, 1] {
                let coefficients = bands.map { band -> Int16 in
                    let divisor = Int(q[band])
                    return Int16(sign * (3 * divisor + divisor / 2))
                }
                // Even divisors give exact halves; odd divisors are just below them.
                let expected = bands.map { Int16(sign * (q[$0].isMultiple(of: 2) ? 4 : 3)) }
                XCTAssertEqual(Codec4CPUReference.quantize(coefficients, table: table, isLuma: isLuma).coefficients,
                               expected)
            }
        }
        let reciprocals = (luma + chroma).map { 1 / Float($0) }
        XCTAssertEqual(table.reciprocalTableFloats(), reciprocals)
        let block = table.toDL3QuantBlock()
        XCTAssertEqual(block.opcode, .quantTable)
        XCTAssertEqual(block.body[0], 3)
        // Bytes [1..6] carry the AC Huffman table IDs (Cr=7, Cb=7, Y=6).
        XCTAssertEqual([u16(block.body, at: 1), u16(block.body, at: 3), u16(block.body, at: 5)], [7, 7, 6])
        for band in 0..<12 {
            let offset = 7 + 6 * band
            let values = (0..<3).map { u16(block.body, at: offset + 2 * $0) }
            XCTAssertEqual(values, band < 10 ? [chroma[band], chroma[band], luma[band]] : [1, 1, 1])
        }
    }

    func testTrailingZerosCountAfterQuantizationAtEveryACPosition() {
        let sixes = Array(repeating: UInt16(6), count: 10)
        let table = Codec4QuantTable(tableId: 0, lumaQ: sixes, chromaQ: sixes)
        for last in 0..<64 {
            var coefficients = Array(repeating: Int16(2), count: 64)
            coefficients[last] = -3
            let result = Codec4CPUReference.quantize(coefficients, table: table, isLuma: true)
            XCTAssertEqual(result.trailingZeros, UInt8(63 - last), "Last nonzero at \(last)")
            XCTAssertEqual(result.coefficients[last], -1)
        }

        let maxQ = Array(repeating: UInt16.max, count: 10)
        let extremes = Codec4QuantTable(tableId: 0, lumaQ: maxQ, chromaQ: maxQ)
        var coefficients = Array(repeating: Int16(0), count: 64)
        coefficients[62] = .min
        coefficients[63] = .max
        let result = Codec4CPUReference.quantize(coefficients, table: extremes, isLuma: false)
        XCTAssertEqual(Array(result.coefficients.suffix(2)), [-1, 0])
        XCTAssertEqual(result.trailingZeros, 1)
    }

    func testZigZagAndCanonicalHuffmanCoverTheFullWireAlphabet() throws {
        let pairs: [(Int16, UInt16)] = [(0, 0), (-1, 1), (1, 2), (-2, 3), (2, 4), (.min, .max), (.max, .max - 1)]
        for (signed, wire) in pairs {
            XCTAssertEqual(Codec4HuffmanSet.zigZag(signed), wire)
            XCTAssertEqual(Codec4HuffmanSet.unZigZag(wire), signed)
        }

        let huffman = Codec4HuffmanSet()
        let blocks = huffman.toDL3HuffmanBlocks()
        XCTAssertEqual(blocks.map { $0.body[0] }, [6, 7, 8, 9, 10])
        for (table, block) in zip(Codec4HuffmanSet.Table.allCases, blocks) {
            let counts = huffman.lengthCounts(for: table)
            let eob = table == .lumaEOB || table == .chromaEOB
            XCTAssertLessThanOrEqual(counts.count, 24)
            XCTAssertEqual(counts.reduce(0) { $0 + Int($1) }, eob ? 64 : 65536)
            let kraftSlots = counts.enumerated().reduce(0) { $0 + (Int($1.element) << (23 - $1.offset)) }
            XCTAssertLessThanOrEqual(kraftSlots, 1 << 24)

            let symbols: [UInt16] = eob ? Array(0...63) : [0, 1, 2, 15, 63, 255, 1023, 4095, 4096, 65534, 65535]
            var writer = DL3LSBBitWriter()
            for symbol in symbols { huffman.encodeSymbol(symbol, to: &writer, table: table) }
            var reader = LSBReader(bytes: writer.finishAligned16(), startingAt: 0)
            for symbol in symbols {
                XCTAssertEqual(try reader.readSymbol(using: block), symbol)
            }
        }
    }

    func testWireTileGroupHasSeparateEOBDPCMAndRowStreamsInCrCbYOrder() throws {
        let huffman = Codec4HuffmanSet()
        let blocks = huffman.toDL3HuffmanBlocks()
        let tiles = [
            tile(y: [13, 0, 0, 17], cb: [-123], cr: [-16320, -1, 2]),
            tile(y: [19], cb: [789, 0, 1], cr: [16320]),
            tile(y: [-11], cb: [-41], cr: [7]),
            tile(y: [13], cb: [-42], cr: [-16320]),
        ]
        let data = Codec4CPUReference.serializeTileGroup(
            widthBlocks: 2, heightBlocks: 2, tiles: tiles, huffman: huffman, quantTableId: 7
        )
        let row0 = Int(u16(data, at: 2)), row1 = Int(u16(data, at: 4))
        XCTAssertEqual(Array(data.prefix(2)), [0x40, 0x31])
        XCTAssertEqual(Array(data[6..<8]), [0, 0])

        var shared = LSBReader(bytes: data, startingAt: 8)
        let eob: [UInt16] = [61, 63, 60, 63, 61, 63, 63, 63, 63, 63, 63, 63]
        for (i, count) in eob.enumerated() {
            XCTAssertEqual(try shared.readSymbol(using: blocks[i % 3 == 2 ? 3 : 4]), count)
        }
        let dcDifferences: [Int16] = [-16320, -123, 13, 32640, 912, 6, -16313, -830, -30, -16327, -1, 24]
        for delta in dcDifferences {
            let code = try shared.readSymbol(using: blocks[2])
            XCTAssertEqual(Codec4HuffmanSet.unZigZag(code), delta)
        }
        XCTAssertEqual(row0, ((shared.bitOffset + 31) / 32) * 4)

        var ac = LSBReader(bytes: data, startingAt: row0)
        let acOrder: [(Int, Int16)] = [(1, -1), (1, 2), (0, 0), (0, 0), (0, 17), (1, 0), (1, 1)]
        for (table, expected) in acOrder {
            let code = try ac.readSymbol(using: blocks[table])
            XCTAssertEqual(Codec4HuffmanSet.unZigZag(code), expected)
        }
        XCTAssertEqual(row1, ((ac.bitOffset + 15) / 16) * 2)
        XCTAssertEqual(row1, data.count, "The all-zero AC row writes no bits")
    }

    func testSolidTileHasExactDCOnlyWireBytes() {
        let data = Codec4CPUReference.serializeTileGroup(
            widthBlocks: 1, heightBlocks: 1, tiles: [tile(y: [0], cb: [0], cr: [0])],
            huffman: Codec4HuffmanSet(), quantTableId: 2
        )
        XCTAssertEqual(Array(data), [0x40, 0x20, 0x08, 0, 0xff, 0xff, 0x03, 0])
    }

    func testDL6950SharpProfileQuantization() {
        let table = Codec4QuantTable.dl6950Sharp
        XCTAssertEqual(table.tableId, 0)
        XCTAssertEqual(table.lumaQ, [16, 16, 16, 32, 4, 4, 8, 2, 2, 4])
        XCTAssertEqual(table.chromaQ, [64, 32, 32, 32, 16, 16, 32, 32, 32, 64])
    }

    func testType2StartupMatchesWireTablesGeometryAndQuantSlots() {
        let yWide: [UInt16] = [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 0, 1024, 2048]
        let cWide: [UInt16] = [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 0, 1024, 0, 2048, 4096]
        let yNormal: [UInt16] = [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 512]
        let cNormal: [UInt16] = [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 0, 128, 0, 256, 0, 512, 1024]
        let eob: [UInt16] = [1, 0, 2, 0, 4, 0, 8, 0, 16, 0, 32, 0, 64, 127, 2]
        let q = Codec4QuantTable(tableId: 7, lumaQ: Codec4QuantTable.balanced.lumaQ,
                                chromaQ: Codec4QuantTable.balanced.chromaQ)
        for format in [UInt8(1), 2, 3] {
            let blocks = DL6950Type2Codec.buildInitBlocks(
                width: 0x0140, height: 0x0090, strideBytes: 0x0600, pixelFormat: format, quantTable: q
            )
            XCTAssertEqual(blocks.map(\.opcode), [
                .decoderInit, .tileConfig, .streamConfig, .huffmanPackedTable, .huffmanPackedTable,
                .huffmanPackedTable, .huffmanPackedTable, .huffmanPackedTable, .quantTable,
            ])
            XCTAssertEqual(blocks[0].encode(), Data([4, 0, 8, 4, 3, 0]))
            XCTAssertEqual(blocks[1].encode(), Data([6, 0, 7, 0, 8, 2, 7, 0]))
            XCTAssertEqual(blocks[2].body, Data([
                3, 4, 2, 2, 0, format, 0, 0x40, 1, 0x90, 0, 0, 6,
                format, 0, 0x40, 1, 0x90, 0, 0, 6, 0, 0,
            ]))
            let y = format == 2 ? yNormal : yWide
            let c = format == 2 ? cNormal : cWide
            let counts = [y, c, c, [0, 0, 0, 16], eob]
            XCTAssertEqual(Array(blocks[3...7]), counts.enumerated().map {
                DL3DataBlock.huffmanPackedTable(tableId: UInt8($0.offset), lengthCounts: $0.element)
            })
            let body = blocks[8].body
            XCTAssertEqual(Array(body.prefix(7)), [7, 1, 0, 1, 0, 0, 0])
            XCTAssertEqual(Array(body.suffix(2)), [0, 0])
            let wireY: [UInt16] = format == 2 ? [16, 16, 16, 16, 1, 4, 4, 4, 1, 3, 3, 5]
                : format == 3 ? [16, 16, 16, 16, 1, 2, 2, 3, 1, 3, 3, 5]
                : [4, 4, 4, 4, 1, 2, 2, 3, 1, 3, 3, 5]
            let wireC: [UInt16] = format == 2 ? [64, 32, 32, 32, 1, 4, 4, 4, 1, 5, 5, 7]
                : format == 3 ? [32, 16, 16, 16, 1, 3, 3, 4, 1, 5, 5, 7]
                : [8, 4, 4, 4, 1, 3, 3, 4, 1, 5, 5, 7]
            for band in 0..<12 {
                XCTAssertEqual((0..<3).map { u16(body, at: 7 + 6 * band + 2 * $0) },
                               [wireC[band], wireC[band], wireY[band]])
            }
        }
    }

    func testType2ZeroGroupMatchesExactPositionedWireFixture() {
        let zero = tile(y: [0], cb: [0], cr: [0])
        let block = Codec4CPUReference.serializeType2TileGroup(
            xPixel: 64, yPixel: 16, tiles: Array(repeating: zero, count: 16), quantTableId: 0
        )
        XCTAssertEqual(block.encode(), Data([
            0x16, 0x00, 0x40, 0xc8, 0x40, 0x00, 0x10, 0x00, 0x16, 0x00, 0x16, 0x00,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]))
    }

    func testType2EOBThresholdDPCMAndOpcodeRelativeRowOffsets() throws {
        let books = DL6950Type2Codec.buildInitBlocks(width: 64, height: 16, strideBytes: 256,
                                                    pixelFormat: 1, quantTable: .lossless)
        let zero = tile(y: [0], cb: [0], cr: [0])
        for (lastYIndex, inverted) in [(63, false), (62, true)] {
            var tiles = Array(repeating: zero, count: 16)
            tiles[0] = tile(y: [11], cb: [-3, 2], cr: [4, -1])
            for index in 8..<16 {
                let last = index == 15 ? lastYIndex : 63
                tiles[index] = tile(y: [7] + Array(repeating: 0, count: last - 1) + [1], cb: [0], cr: [0])
            }
            let data = Codec4CPUReference.serializeType2TileGroup(
                xPixel: 128, yPixel: 32, tiles: tiles, quantTableId: 7
            ).encode()
            XCTAssertEqual(data[3], inverted ? 0xcf : 0x8f)
            let row0 = Int(u16(data, at: 8)) + 2
            let row1 = Int(u16(data, at: 10)) + 2
            var shared = LSBReader(bytes: data, startingAt: 12)
            let wirePlanes = [1, 2, 0] // Cb, Cr, Y
            for tile in tiles {
                let zeros = tile.trailingZeros
                XCTAssertEqual(try shared.readSymbol(using: books[7]), UInt16(63 - zeros[1]))
                XCTAssertEqual(try shared.readSymbol(using: books[7]), UInt16(63 - zeros[2]))
                XCTAssertEqual(try shared.readSymbol(using: books[7]), UInt16(inverted ? 63 - zeros[0] : zeros[0]))
            }
            var previous: [Int16] = [0, 0, 0]
            for tile in tiles {
                for plane in wirePlanes {
                    let dc = tile.coefficients[plane * 64]
                    XCTAssertEqual(Codec4HuffmanSet.unZigZag(try shared.readSymbol(using: books[5])), dc - previous[plane])
                    previous[plane] = dc
                }
            }
            XCTAssertEqual(row0, ((shared.bitOffset + 15) / 16) * 2)
            var top = LSBReader(bytes: data, startingAt: row0)
            XCTAssertEqual(Codec4HuffmanSet.unZigZag(try top.readSymbol(using: books[4])), 2)
            XCTAssertEqual(Codec4HuffmanSet.unZigZag(try top.readSymbol(using: books[4])), -1)
            XCTAssertEqual(row1, row0 + 2, "A short AC stream pads to 2 bytes, not 4")
            var bottom = LSBReader(bytes: data, startingAt: row1)
            for index in 8..<16 {
                for coefficient in 1..<(64 - Int(tiles[index].trailingZeros[0])) {
                    XCTAssertEqual(Codec4HuffmanSet.unZigZag(try bottom.readSymbol(using: books[3])),
                                   tiles[index].coefficients[coefficient])
                }
            }
            XCTAssertEqual(data.count, ((bottom.bitOffset + 15) / 16) * 2)
        }
    }

    func testType2DenseGroupRetainsMaximumACWithoutChangingDC() throws {
        var random = Bytes()
        // These randomly varied, nonzero AC ranks each cost 15 bits in the NM32 books.
        func densePlane(dc: Int16) -> [Int16] {
            [dc] + (0..<63).map { _ in Codec4HuffmanSet.unZigZag(127 + UInt16(random.next() & 0x7f)) }
        }
        let tiles = (0..<16).map { index in
            let dc = Int16(index)
            var y = densePlane(dc: dc)
            if index % 8 < 7 { y[43] = 0 }
            return tile(y: y, cb: densePlane(dc: -dc), cr: densePlane(dc: 2 * dc))
        }
        let block = Codec4CPUReference.serializeType2TileGroup(xPixel: 0, yPixel: 0, tiles: tiles, quantTableId: 0)
        let wire = block.encode()
        XCTAssertEqual(block.opcode, .codec4TileGroup)
        // Cutoff 43 omits seven trailing luma zeros per row, fitting two 1922-byte
        // AC rows after the 12-byte header and 84-byte shared section. Cutoff 44
        // writes the zeros and the next coefficients, exceeding the block limit.
        XCTAssertEqual(wire.count, DL3DataBlock.maxTotalBytes)

        let books = DL6950Type2Codec.buildInitBlocks(width: 64, height: 16, strideBytes: 256,
                                                    pixelFormat: 1, quantTable: .lossless)
        var shared = LSBReader(bytes: wire, startingAt: 12)
        let invertLuma = wire[3] & 0x40 != 0
        let wirePlanes = [1, 2, 0] // Cb, Cr, Y
        var lastIndices: [Int] = []
        for tile in tiles {
            for plane in wirePlanes {
                let rank = Int(try shared.readSymbol(using: books[7]))
                let last = plane == 0 && !invertLuma ? 63 - rank : rank
                XCTAssertLessThanOrEqual(last, 63 - Int(tile.trailingZeros[plane]))
                lastIndices.append(last)
            }
        }
        XCTAssertEqual(lastIndices, (0..<16).flatMap { [43, 43, $0 % 8 < 7 ? 42 : 43] })
        var previous: [Int16] = [0, 0, 0]
        for tile in tiles {
            for plane in wirePlanes {
                previous[plane] += Codec4HuffmanSet.unZigZag(try shared.readSymbol(using: books[5]))
                XCTAssertEqual(previous[plane], tile.coefficients[plane * 64])
            }
        }
        for row in 0..<2 {
            let rowOffset = Int(u16(wire, at: 8 + 2 * row)) + 2
            var ac = LSBReader(bytes: wire, startingAt: rowOffset)
            for index in (8 * row)..<(8 * (row + 1)) {
                for (slot, plane) in wirePlanes.enumerated() {
                    let last = lastIndices[index * 3 + slot]
                    for coefficient in 0..<last {
                        XCTAssertEqual(Codec4HuffmanSet.unZigZag(try ac.readSymbol(using: books[plane == 0 ? 3 : 4])),
                                       tiles[index].coefficients[plane * 64 + 1 + coefficient])
                    }
                }
            }
            let end = row == 0 ? Int(u16(wire, at: 10)) + 2 : wire.count
            XCTAssertEqual(end, ((ac.bitOffset + 15) / 16) * 2)
        }
    }

    func testMetalType2ClipsDeduplicatesAndPadsRightAndBottomGroups() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device available") }
        let width = 65, height = 17
        let textureWidth = width + 1, textureHeight = height + 1
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: textureWidth, height: textureHeight, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let pixels = makeBGRA(width: textureWidth, height: textureHeight) { x, y in
            x == 64 && y == 16 ? (255, 0, 255) : (0, 255, 0)
        }
        pixels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, textureWidth, textureHeight), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: textureWidth * 4)
        }

        let metal = try MetalCodec4Encoder(device: device, quantTable: .lossless)
        let damage = [
            CGRect(x: 63.75, y: 15.75, width: 1, height: 1),
            CGRect(x: 64, y: 16, width: 3, height: 3),
            CGRect(x: 65, y: 17, width: 3, height: 3),
        ]
        let blocks = try metal.encodeType2DirtyBlocks(texture: texture, dirtyRects: damage, width: width, height: height)
        XCTAssertEqual(blocks.map { [u16($0.body, at: 1), u16($0.body, at: 3)] },
                       [[0, 0], [64, 0], [0, 16], [64, 16]])
        XCTAssertTrue(blocks.allSatisfy { $0.opcode == .codec4TileGroup })
        let edgeTile = Codec4CPUReference.encodeType2BGRA8Tile(
            makeBGRA(width: 8, height: 8) { _, _ in (255, 0, 255) }, quantTable: .lossless, profile: .nm32
        )
        XCTAssertEqual(blocks.last, Codec4CPUReference.serializeType2TileGroup(
            xPixel: 64, yPixel: 16, tiles: Array(repeating: edgeTile, count: 16), quantTableId: 0
        ))
    }

    func testMetalType2SnapsInteriorDamageAndMatchesProfileQuantizedCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device available") }
        let width = 512, height = 48
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var random = Bytes()
        let bgra = makeBGRA(width: width, height: height) { x, _ in
            // Adjacent opposite-color tiles maximize chroma DC differences; the
            // split tile does the same for coarse AC before profile quantization.
            switch (x / 8) % 4 {
            case 0: return (255, 0, 255)
            case 1: return (0, 255, 0)
            case 2: return x % 8 < 4 ? (255, 0, 255) : (0, 255, 0)
            default: return (random.next(), random.next(), random.next())
            }
        }
        bgra.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }

        let metal = try MetalCodec4Encoder(device: device, quantTable: .lossless)
        let damage = [
            CGRect(x: 100, y: 20, width: 10, height: 10),
            CGRect(x: 150, y: 24, width: 10, height: 2),
        ]
        let positions = [0, 64, 128, 192]
        let profiles: [(UInt8, DL6950Type2Codec.Profile)] = [(1, .nm32), (2, .normal), (3, .wide)]
        for (format, profile) in profiles {
            let blocks = try metal.encodeType2DirtyBlocks(
                texture: texture, dirtyRects: damage, width: width, height: height, pixelFormat: format
            )
            XCTAssertEqual(blocks.map { [u16($0.body, at: 1), u16($0.body, at: 3)] },
                           positions.map { [UInt16($0), 16] })
            let expected = positions.map { x in
                let tiles = (0..<16).map { index in
                    Codec4CPUReference.encodeType2BGRA8Tile(
                        extractTile(bgra, width: width, height: height, x: x / 8 + index % 8, y: 2 + index / 8),
                        quantTable: .lossless, profile: profile
                    )
                }
                return Codec4CPUReference.serializeType2TileGroup(
                    xPixel: UInt16(x), yPixel: 16, tiles: tiles, quantTableId: 0, pixelFormat: format
                )
            }
            XCTAssertEqual(blocks, expected, "Type-2 pixel format \(format)")
        }
    }

    func testMetalMatchesCPUForAllCoefficientsAndSplitTileGroupBytes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device available") }
        let width = 257, height = 129 // Exercise right and bottom partial tiles.
        var random = Bytes()
        let tiePixels: [UInt8] = [255, 0, 0, 255, 0, 32, 32, 0]
        let bgra = makeBGRA(width: width, height: height) { x, y in
            if y < 2 && x < 4 {
                let v = tiePixels[y * 4 + x]
                return (v, v, v)
            }
            switch x {
            case 0..<80:
                return (UInt8(truncatingIfNeeded: x * 3 + y), UInt8(y), UInt8(truncatingIfNeeded: 255 - x + y))
            case 80..<144:
                let ink = (x % 11 < 2 && y % 17 < 13) || (x % 11 < 8 && y % 17 == 5)
                return ink ? (0, 0, 0) : (240, 250, 255)
            case 144..<208:
                return y < 64 ? (0, 255, 0) : (255, 0, 255)
            default:
                return (random.next(), random.next(), random.next())
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        bgra.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }

        let columns = (width + 7) / 8, rows = (height + 7) / 8
        // Submit the narrow right edge first so GPU buffer order differs from frame raster order.
        let rects = [
            Codec4TileRect(x: columns - 1, y: 0, width: 1, height: rows),
            Codec4TileRect(x: 0, y: 0, width: columns - 1, height: rows),
        ]
        let huffman = Codec4HuffmanSet()
        var tieLuma = Codec4QuantTable.fast.lumaQ
        tieLuma[9] = 82 // HH1 coefficients ±287 sit exactly at ±3.5, despite the Float reciprocal.
        let tieTable = Codec4QuantTable(tableId: 3, lumaQ: tieLuma, chromaQ: Codec4QuantTable.fast.chromaQ)
        for table in [Codec4QuantTable.lossless, .balanced, tieTable] {
            let metal = try MetalCodec4Encoder(device: device, quantTable: table)
            let initBlocks = metal.buildStreamInitBlocks(width: UInt16(width), height: UInt16(height), strideBytes: 2048)
            XCTAssertEqual(initBlocks.map(\.opcode), [
                .decoderInit, .streamConfig, .tileConfig, .quantTable,
                .huffmanPackedTable, .huffmanPackedTable, .huffmanPackedTable, .huffmanPackedTable, .huffmanPackedTable,
            ])
            XCTAssertEqual(initBlocks[0].encode(), Data([4, 0, 8, 8, 2, 0]))
            XCTAssertEqual(Array(initBlocks[1].body.prefix(4)), [9, 10, 8, 8])
            XCTAssertEqual(initBlocks[3].body[0], table.tableId)
            XCTAssertEqual(initBlocks.dropFirst(4).map { $0.body[0] }, [6, 7, 8, 9, 10])

            let cpu = (0..<(rows * columns)).map { index in
                let tile = extractTile(bgra, width: width, height: height, x: index % columns, y: index / columns)
                return Codec4CPUReference.encodeBGRA8Tile(tile, quantTable: table)
            }
            if table.tableId == tieTable.tableId {
                // Level-1 quadrant-major order places (bx=0,by=0) at +0 (48) and (bx=1,by=0) at +4 (52).
                XCTAssertEqual([cpu[0].coefficients[48], cpu[0].coefficients[52]], [4, -4])
            }
            try metal.withQuantizedTiles(rects, from: texture) { buffer in
                XCTAssertEqual(buffer.count, cpu.count)
                var i = 0
                for rect in rects {
                    for y in rect.y..<(rect.y + rect.height) {
                        for x in rect.x..<(rect.x + rect.width) {
                            let expected = cpu[y * columns + x]
                            let tile = buffer[i]
                            let context = "tile (\(x), \(y)), quant table \(table.tableId)"
                            XCTAssertEqual((0..<192).map { tile.coefficient($0) }, expected.coefficients, context)
                            XCTAssertEqual((0..<3).map { tile.trailingZeros(in: $0) }, expected.trailingZeros, context)
                            i += 1
                        }
                    }
                }
            }

            let packets = try metal.encodeTileRects(rects, from: texture)
            XCTAssertGreaterThan(packets.count, rects.count, "The large rect needs multiple StoreBlocks")
            var visited = Set<Int>()
            for packet in packets {
                let r = packet.rect
                guard r.x >= 0, r.y >= 0, r.width > 0, r.height > 0,
                      r.x + r.width <= columns, r.y + r.height <= rows else {
                    XCTFail("Out-of-bounds packet: \(r)")
                    continue
                }
                var cpuTiles: [Codec4CPUReference.QuantizedTile] = []
                for y in r.y..<(r.y + r.height) {
                    for x in r.x..<(r.x + r.width) {
                        let index = y * columns + x
                        XCTAssertTrue(visited.insert(index).inserted, "Tile \(x), \(y) was encoded twice")
                        cpuTiles.append(cpu[index])
                    }
                }
                let expected = Codec4CPUReference.serializeTileGroup(
                    widthBlocks: r.width, heightBlocks: r.height, tiles: cpuTiles, huffman: huffman,
                    quantTableId: table.tableId
                )
                XCTAssertEqual(packet.payload, expected, "\(r), quant table \(table.tableId)")
                XCTAssertLessThanOrEqual(packet.payload.count, DL3DataBlock.maxTotalBytes - 10)
                let wire = DL3DataBlock.storeBlock(ifbAddress: 0, payload: packet.payload).encode()
                XCTAssertLessThanOrEqual(wire.count, DL3DataBlock.maxTotalBytes)
            }
            XCTAssertEqual(visited, Set(0..<(rows * columns)))
        }
    }

    func testParallelType2DirtyBlocksAndCoalescedPayloadsMatchBitExact() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device available") }
        // 1024×256 -> 16×16 = 256 groups (>= 64), exercising multi-chunk parallel serialization,
        // mixed smooth/edge/high-entropy noise tiles, slab splits, and potential AC-cutoff paths.
        let width = 1024, height = 256
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        var random = Bytes()
        let bgra = makeBGRA(width: width, height: height) { x, y in
            switch (x / 256, y / 128) {
            case (0, 0):
                return (UInt8(x & 0xff), UInt8((y * 2) & 0xff), UInt8((x ^ y) & 0xff))
            case (1, 0):
                return (x % 16 < 8 && y % 16 < 8) ? (240, 248, 255) : (12, 24, 36)
            case (2, _), (3, 1):
                return (random.next(), random.next(), random.next())
            default:
                return (0, 128, 255)
            }
        }
        bgra.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
        }

        let metal = try MetalCodec4Encoder(device: device, quantTable: .lossless)
        let columns = width / 64
        let rows = height / 16
        let expectedPositions = (0..<(columns * rows)).map { index -> [UInt16] in
            [UInt16((index % columns) * 64), UInt16((index / columns) * 16)]
        }

        for format in [UInt8(1), 2, 3] {
            let blocksA = try metal.encodeType2DirtyBlocks(
                texture: texture, dirtyRects: [], width: width, height: height, pixelFormat: format
            )
            let blocksB = try metal.encodeType2DirtyBlocks(
                texture: texture, dirtyRects: [], width: width, height: height, pixelFormat: format
            )
            XCTAssertEqual(blocksA.count, columns * rows)
            XCTAssertEqual(blocksA, blocksB, "Parallel Type-2 encoding must be deterministic (format \(format))")
            XCTAssertEqual(
                blocksA.map { [u16($0.body, at: 1), u16($0.body, at: 3)] },
                expectedPositions
            )

            let expectedWire = blocksA.reduce(into: Data()) { $0.append($1.encode()) }
            let slabs = try metal.encodeType2CoalescedPayloads(
                texture: texture, dirtyRects: [], width: width, height: height,
                pixelFormat: format, maxPayloadBytes: 4064
            )
            XCTAssertFalse(slabs.isEmpty)
            for slab in slabs {
                XCTAssertGreaterThan(slab.count, 0)
                XCTAssertLessThanOrEqual(slab.count, 4064)
            }
            let coalescedWire = slabs.reduce(into: Data()) { $0.append($1) }
            XCTAssertEqual(coalescedWire, expectedWire, "Coalesced slabs must match DL3DataBlock.encode() wire bytes")
        }

        // Also verify small (< 64 groups) single-threaded coalesced path matches bit-exact.
        let smallDamage = [CGRect(x: 512, y: 0, width: 200, height: 64)]
        let smallBlocks = try metal.encodeType2DirtyBlocks(
            texture: texture, dirtyRects: smallDamage, width: width, height: height, pixelFormat: 1
        )
        XCTAssertLessThan(smallBlocks.count, 64)
        let smallSlabs = try metal.encodeType2CoalescedPayloads(
            texture: texture, dirtyRects: smallDamage, width: width, height: height,
            pixelFormat: 1, maxPayloadBytes: 4064
        )
        for slab in smallSlabs {
            XCTAssertGreaterThan(slab.count, 0)
            XCTAssertLessThanOrEqual(slab.count, 4064)
        }
        XCTAssertEqual(
            smallSlabs.reduce(into: Data()) { $0.append($1) },
            smallBlocks.reduce(into: Data()) { $0.append($1.encode()) }
        )
    }

    private func tile(y: [Int16], cb: [Int16], cr: [Int16]) -> Codec4CPUReference.QuantizedTile {
        var values: [Int16] = []
        for plane in [y, cb, cr] {
            values.append(contentsOf: plane)
            values.append(contentsOf: repeatElement(0, count: 64 - plane.count))
        }
        return .init(coefficients: values, trailingZeros: [y, cb, cr].map { UInt8(64 - $0.count) })
    }

    private func makeBGRA(
        width: Int, height: Int, pixel: (Int, Int) -> (b: UInt8, g: UInt8, r: UInt8)
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let color = pixel(x, y)
                bytes.append(color.b)
                bytes.append(color.g)
                bytes.append(color.r)
                bytes.append(UInt8(truncatingIfNeeded: x * 17 + y * 29))
            }
        }
        return bytes
    }

    private func extractTile(_ frame: [UInt8], width: Int, height: Int, x: Int, y: Int) -> [UInt8] {
        var tile: [UInt8] = []
        tile.reserveCapacity(256)
        for row in 0..<8 {
            for col in 0..<8 {
                let offset = 4 * (min(y * 8 + row, height - 1) * width + min(x * 8 + col, width - 1))
                tile.append(contentsOf: frame[offset..<(offset + 4)])
            }
        }
        return tile
    }

    private func u16(_ data: Data, at i: Int) -> UInt16 {
        UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    private struct Bytes {
        var state: UInt32 = 0x953b_44a9

        mutating func next() -> UInt8 {
            state = 1664525 &* state &+ 1013904223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
    }

    private struct LSBReader {
        enum Failure: Error { case endOfStream, invalidCode }

        let bytes: Data
        var bitOffset: Int

        init(bytes: Data, startingAt byteOffset: Int) {
            self.bytes = bytes
            bitOffset = 8 * byteOffset
        }

        mutating func readSymbol(using table: DL3DataBlock) throws -> UInt16 {
            var code: UInt32 = 0
            for i in 0..<24 {
                guard bitOffset / 8 < bytes.count else { throw Failure.endOfStream }
                code = (code << 1) | UInt32((bytes[bitOffset / 8] >> (bitOffset % 8)) & 1)
                bitOffset += 1
                let limit = word(table.body, at: 1 + 4 * i)
                if code < limit {
                    let base = word(table.body, at: 97 + 4 * i)
                    guard let symbol = UInt16(exactly: code &- base) else { throw Failure.invalidCode }
                    return symbol
                }
            }
            throw Failure.invalidCode
        }

        private func word(_ bytes: Data, at offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
    }
}

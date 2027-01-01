#!/usr/bin/env swift
import CryptoKit
import Foundation

let vendorRelativePath = "Sources/MarsDawnKit/Resources/Preview/vendor"
let vendoredFiles = [
    "mermaid.min.js",
    "katex.min.js",
    "highlight.min.js",
    "js-yaml.umd.min.js",
]
let compressedExtension = "lzfse"

enum Mode {
    case compress
    case check
    case restore
}

func writeStderr(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
}

func fail(_ message: String, code: Int32 = 1) -> Never {
    writeStderr("error: \(message)")
    exit(code)
}

func parseMode(_ arguments: ArraySlice<String>) -> Mode {
    switch Array(arguments) {
    case []:
        return .compress
    case ["--check"]:
        return .check
    case ["--restore"]:
        return .restore
    default:
        fail("usage: swift Scripts/compress-preview-vendor.swift [--check | --restore]", code: 64)
    }
}

func vendorDirectory() -> URL {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let vendor = root.appendingPathComponent(vendorRelativePath, isDirectory: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: vendor.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        fail("expected vendor directory at \(vendorRelativePath) (run from the repository root)")
    }
    return vendor
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func compressLZFSE(_ data: Data) throws -> Data {
    try (data as NSData).compressed(using: .lzfse) as Data
}

func decompressLZFSE(_ data: Data) throws -> Data {
    try (data as NSData).decompressed(using: .lzfse) as Data
}

func compressAll(in vendor: URL) throws {
    let fm = FileManager.default
    for name in vendoredFiles {
        let rawURL = vendor.appendingPathComponent(name)
        let compressedURL = rawURL.appendingPathExtension(compressedExtension)
        if !fm.fileExists(atPath: rawURL.path), !fm.fileExists(atPath: compressedURL.path) {
            fail("missing \(name) (and \(name).\(compressedExtension)) in \(vendorRelativePath)")
        }
    }

    for name in vendoredFiles {
        let rawURL = vendor.appendingPathComponent(name)
        let compressedURL = rawURL.appendingPathExtension(compressedExtension)
        if fm.fileExists(atPath: rawURL.path) {
            let raw = try Data(contentsOf: rawURL)
            let compressed = try compressLZFSE(raw)
            try compressed.write(to: compressedURL, options: .atomic)
            let written = try Data(contentsOf: compressedURL)
            let verified = try decompressLZFSE(written)
            guard verified == raw else {
                fail("decompressed bytes did not match original for \(name)")
            }
            try fm.removeItem(at: rawURL)
            print("\(name): \(raw.count) -> \(compressed.count) bytes  sha256 \(sha256Hex(raw))")
        } else {
            let compressed = try Data(contentsOf: compressedURL)
            let raw = try decompressLZFSE(compressed)
            print("\(name): \(raw.count) -> \(compressed.count) bytes  sha256 \(sha256Hex(raw)) (unchanged)")
        }
    }
}

func checkAll(in vendor: URL) {
    let fm = FileManager.default
    var failed = false

    for name in vendoredFiles {
        let rawURL = vendor.appendingPathComponent(name)
        let compressedURL = rawURL.appendingPathExtension(compressedExtension)
        if fm.fileExists(atPath: rawURL.path) {
            writeStderr("error: uncompressed \(name) exists beside \(name).\(compressedExtension)")
            failed = true
        }
        guard fm.fileExists(atPath: compressedURL.path) else {
            writeStderr("error: missing \(name).\(compressedExtension)")
            failed = true
            continue
        }
        do {
            let committed = try Data(contentsOf: compressedURL)
            let raw = try decompressLZFSE(committed)
            let recompressed = try compressLZFSE(raw)
            if recompressed != committed {
                writeStderr("error: \(name).\(compressedExtension) does not match recompressed bytes (\(recompressed.count) vs \(committed.count) bytes)")
                failed = true
            } else {
                print("\(name): ok (\(raw.count) -> \(committed.count) bytes, sha256 \(sha256Hex(raw)))")
            }
        } catch {
            writeStderr("error: failed to verify \(name).\(compressedExtension): \(error)")
            failed = true
        }
    }

    if failed {
        exit(1)
    }
}

func restoreAll(in vendor: URL) throws {
    let fm = FileManager.default
    for name in vendoredFiles {
        let compressedURL = vendor.appendingPathComponent(name).appendingPathExtension(compressedExtension)
        guard fm.fileExists(atPath: compressedURL.path) else {
            fail("missing \(name).\(compressedExtension) in \(vendorRelativePath)")
        }
    }

    for name in vendoredFiles {
        let rawURL = vendor.appendingPathComponent(name)
        let compressedURL = rawURL.appendingPathExtension(compressedExtension)
        let compressed = try Data(contentsOf: compressedURL)
        let raw = try decompressLZFSE(compressed)
        try raw.write(to: rawURL, options: .atomic)
        try fm.removeItem(at: compressedURL)
        print("\(name): restored (\(raw.count) bytes, sha256 \(sha256Hex(raw)))")
    }
}

let mode = parseMode(CommandLine.arguments.dropFirst())
let vendor = vendorDirectory()
do {
    switch mode {
    case .compress:
        try compressAll(in: vendor)
    case .check:
        checkAll(in: vendor)
    case .restore:
        try restoreAll(in: vendor)
    }
} catch {
    fail("\(error)")
}

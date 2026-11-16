//
//  PhotoThumbnailService.swift
//  Nearo
//
//  High-performance thumbnail generation and caching for phone photos.
//  Uses ImageIO downsampling and a two-tier cache (memory + disk)
//  so large photos (e.g. 5–50MB) never load fully into RAM for gallery tiles.
//

import AppKit
import Foundation
import ImageIO

public actor PhotoThumbnailService {
    public static let shared = PhotoThumbnailService()

    private let memoryCache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    private init() {
        memoryCache.countLimit = 800
        memoryCache.totalCostLimit = 64 * 1024 * 1024 // 64 MB
    }

    private func cacheDirectory(for deviceId: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("Nearo/Thumbnails/\(deviceId)", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func diskCacheURL(for photo: PhonePhoto, deviceId: String) -> URL {
        let safeKey = "\(photo.id)_\(Int(photo.modifiedDate.timeIntervalSince1970))"
            .unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }
            .joined()
        return cacheDirectory(for: deviceId).appendingPathComponent("\(safeKey).jpg")
    }

    /// Synchronously check if a thumbnail is already in RAM.
    public func cachedThumbnail(for photo: PhonePhoto) -> NSImage? {
        memoryCache.object(forKey: photo.id as NSString)
    }

    /// Retrieve or generate a downsampled thumbnail (target max pixel size 320).
    public func thumbnail(for photo: PhonePhoto, deviceId: String, maxPixelSize: CGFloat = 320) async -> NSImage? {
        let cacheKey = photo.id as NSString
        if let cached = memoryCache.object(forKey: cacheKey) {
            return cached
        }

        let diskFile = diskCacheURL(for: photo, deviceId: deviceId)
        if FileManager.default.fileExists(atPath: diskFile.path),
           let diskImage = NSImage(contentsOf: diskFile) {
            memoryCache.setObject(diskImage, forKey: cacheKey)
            return diskImage
        }

        if let existing = inFlight[photo.id] {
            return await existing.value
        }

        let task = Task<NSImage?, Never> {
            guard !Task.isCancelled else { return nil }
            return self.generateThumbnail(from: photo.url, diskFile: diskFile, maxPixelSize: maxPixelSize)
        }
        inFlight[photo.id] = task

        let image = await task.value
        inFlight[photo.id] = nil

        if let image {
            memoryCache.setObject(image, forKey: cacheKey)
        }
        return image
    }

    private func generateThumbnail(from sourceURL: URL, diskFile: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            try? jpegData.write(to: diskFile, options: .atomic)
        }

        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

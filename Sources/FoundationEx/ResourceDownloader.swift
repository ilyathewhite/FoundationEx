//
//  ResourceDownloader.swift
//  FoundationEx
//
//  Created by Ilya Belenkiy on 6/12/25.
//

import Foundation

public actor ResourceDownloader<T: Sendable> {
    class TaskBox: NSObject {
        let task: Task<T, Error>

        init(task: Task<T, Error>) {
            self.task = task
        }
    }

    private let semaphore: AsyncSemaphore
    private let cache = NSCache<NSURL, TaskBox>()

    public init(maxConcurrentCount: Int) {
        semaphore = .init(maxCount: maxConcurrentCount)
    }

    private func download(url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: .init(url: url))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSURLErrorFailingURLErrorKey: url])
        }
        return data
    }

    public func download(url: URL, process: @escaping @Sendable (Data) async throws -> T) async throws -> T {
        let key = url as NSURL
        let box: TaskBox
        if let cached = cache.object(forKey: key) {
            box = cached
        }
        else {
            // Register the shared work before suspending for a permit.
            box = TaskBox(task: Task {
                await semaphore.aquire()
                defer { Task { await semaphore.release() } }
                let data = try await download(url: url)
                return try await process(data)
            })
            cache.setObject(box, forKey: key)
        }
        do {
            return try await box.task.value
        }
        catch {
            if cache.object(forKey: key) === box {
                cache.removeObject(forKey: key)
            }
            throw error
        }
    }
}

//
// TrackPool.swift
// macSubtitleOCR
//
// Created by Ethan Dye on 11/29/26.
// Copyright © 2024-2026 Ethan Dye. All rights reserved.
//

/// A track as `TrackPool` takes it: its number, and how to open it once the pool reaches it.
struct PoolTrack<Item: Sendable> {
    let number: Int
    /// Reads the track and says what to do with it, or returns nil to pass over it. Throwing fails the track.
    ///
    /// It is only called once the pool has started every item of the tracks before it, so a track is read
    /// no sooner than its items are needed.
    let open: () throws -> OpenedTrack<Item>?
}

/// A track `TrackPool` has opened: its items, the work run on each one, and what to do once all are done.
struct OpenedTrack<Item: Sendable> {
    let items: [Item]
    let process: @Sendable (Item) async -> Void
    /// Called once every item has been processed, before later tracks are done. Throwing fails the track.
    let finish: () async throws -> Void
}

/// Runs the items of every track through one task group, at most `maxConcurrentTasks` at a time.
///
/// Running each track's items in a group of its own leaves the pool short of work while the last items
/// of each track finish, so the next track's items start as soon as there is room for them instead. Each
/// track is still finished, its files written, as soon as its own items are done.
enum TrackPool {
    /// Processes `tracks`, calling `onFailure` with the number of each track whose `open` or `finish`
    /// threw. The other tracks are processed all the same.
    static func run<Item: Sendable>(_ tracks: [PoolTrack<Item>], maxConcurrentTasks: Int,
                                    onFailure: (_ track: Int, _ error: any Error) -> Void) async {
        var upcoming = tracks.enumerated().makeIterator()
        // The track whose items are being started, by its position in `tracks`.
        var current: (id: Int, items: IndexingIterator<[Item]>, process: @Sendable (Item) async -> Void)?
        // Every opened track with items still to finish, by its position in `tracks`.
        var open: [Int: (number: Int, remaining: Int, finish: () async throws -> Void)] = [:]

        func finish(_ id: Int) async {
            guard let track = open.removeValue(forKey: id) else { return }
            do {
                try await track.finish()
            } catch {
                onFailure(track.number, error)
            }
        }

        // The next item to start, with the track it belongs to, opening tracks as they are reached.
        func next() async -> (id: Int, work: @Sendable () async -> Void)? {
            while true {
                if var track = current, let item = track.items.next() {
                    current = track
                    let process = track.process
                    return (track.id, { await process(item) })
                }
                current = nil
                guard let (id, track) = upcoming.next() else { return nil }
                let opened: OpenedTrack<Item>?
                do {
                    opened = try track.open()
                } catch {
                    onFailure(track.number, error)
                    continue
                }
                guard let opened else { continue }
                open[id] = (track.number, opened.items.count, opened.finish)
                if opened.items.isEmpty {
                    await finish(id)
                } else {
                    current = (id, opened.items.makeIterator(), opened.process)
                }
            }
        }

        // Keep at most `maxConcurrentTasks` items in flight by refilling the group as tasks finish.
        // Adding every item up front and gating on a semaphore leaves the surplus tasks spinning on the
        // cooperative thread pool, which starves the continuations Vision needs to complete a request.
        await withTaskGroup(of: Int.self) { group in
            for _ in 0 ..< maxConcurrentTasks {
                guard let (id, work) = await next() else { break }
                group.addTask {
                    await work()
                    return id
                }
            }

            while let id = await group.next() {
                // Start the next item before finishing a track, so the pool is not left a task short
                // while the track's files are written.
                if let (nextID, work) = await next() {
                    group.addTask {
                        await work()
                        return nextID
                    }
                }
                open[id]?.remaining -= 1
                if open[id]?.remaining == 0 {
                    await finish(id)
                }
            }
        }
    }
}

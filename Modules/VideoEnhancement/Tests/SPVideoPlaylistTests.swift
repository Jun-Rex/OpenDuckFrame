import Foundation

@main enum SPVideoPlaylistTests {
    @MainActor static func main() {
        let queue = VideoPlaylist()
        let files = ["01.mp4", "02.mkv", "10.mov"].map { URL(fileURLWithPath: "/Shows/" + $0) }
        let extra = URL(fileURLWithPath: "/Other/02.mkv")
        precondition(queue.index == -1 && queue.next == nil)
        queue.reset(files[0])
        precondition(queue.reachedEnd() == nil)
        precondition(queue.applyDirectory(files, current: 0))
        precondition(!queue.applyDirectory(files, current: 0))
        queue.reset(files[0])
        precondition(queue.reachedEnd() == nil)
        queue.autoplay = false
        queue.autoplay = true
        precondition(!queue.applyDirectory(files, current: 0))
        queue.markFailed()
        precondition(queue.failed && queue.next == nil && queue.items == files)
        queue.didOpen(1)
        precondition(!queue.failed && queue.next == 2)
        queue.reset(files[1])
        queue.applyDirectory(files, current: 1)
        precondition(queue.index == 1 && queue.next == 2)
        queue.autoplay = false
        precondition(queue.next == nil)
        queue.autoplay = true
        queue.didOpen(2)
        precondition(queue.next == nil)
        queue.append([files[1], extra, URL(fileURLWithPath: "/Other/../Other/02.mkv")])
        precondition(queue.items == files + [extra] && queue.index == 2 && queue.next == 3)
        queue.remove(2)
        precondition(queue.items.count == 4)
        queue.remove(0)
        precondition(queue.index == 1 && queue.items[queue.index] == files[2])
        queue.didOpen(2)
        queue.applyDirectory([extra], current: 0)
        precondition(queue.index == 2 && queue.next == nil && queue.items == [files[1], files[2], extra])
        queue.keepCurrent()
        queue.applyDirectory(files, current: 0)
        precondition(queue.items == [extra] && queue.index == 0 && queue.next == nil)
        queue.reset(files[0])
        queue.applyDirectory(files, current: 0)
        queue.applyDirectory([], current: nil)
        precondition(queue.items == [files[0]] && queue.index == 0)
        queue.reset()
        queue.append([extra])
        precondition(queue.items.isEmpty && queue.index == -1)
        print("PASS playlist cursor, last item, autoplay, duplicate paths, editing, stale scans and teardown")
    }
}

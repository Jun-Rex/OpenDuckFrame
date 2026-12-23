#pragma once
#include <condition_variable>
#include <deque>
#include <mutex>

namespace sp::offline {
/// Passes items in order from one thread to another. The sender may run a little ahead.
/// Either side can close it: sending then stops, and receiving ends after the last item.
template <class T> class Handoff {
    std::mutex _mutex;
    std::condition_variable _changed;
    std::deque<T> _items;
    const size_t _ahead;
    bool _closed = false;

public:
    explicit Handoff(size_t ahead = 2) : _ahead(ahead) {}
    bool send(T item) {
        std::unique_lock lock(_mutex);
        _changed.wait(lock, [&] { return _closed || _items.size() < _ahead; });
        if (_closed) return false;
        _items.push_back(std::move(item));
        _changed.notify_all();
        return true;
    }
    bool receive(T &item) {
        std::unique_lock lock(_mutex);
        _changed.wait(lock, [&] { return _closed || !_items.empty(); });
        if (_items.empty()) return false;
        item = std::move(_items.front());
        _items.pop_front();
        _changed.notify_all();
        return true;
    }
    void close() {
        std::lock_guard lock(_mutex);
        _closed = true;
        _changed.notify_all();
    }
};
}

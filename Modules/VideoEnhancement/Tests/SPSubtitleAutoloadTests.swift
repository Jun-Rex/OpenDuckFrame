import Foundation

@main enum SPSubtitleAutoloadTests {
    static func main() {
        let movies = ["课程.mp4", "课程 - 2.mkv", "课程 - 20.mov"].map { URL(fileURLWithPath: "/Shows/" + $0) }
        let names = ["课程.en.srt", "课程 - 2.zh.srt", "课程 - 2.ass", "课程 - 20.zh.vtt", "课程 - 2.mkv.ai.zh.srt"]
        func matches(_ row: Int, _ candidates: [String]) -> [String] {
            SPSubtitleAutoload.rankedMatches(videoFileName: movies[row].lastPathComponent,
                                              candidates: candidates, uiLanguage: "zh-Hans", mediaFiles: movies)
        }
        precondition(matches(0, names) == ["课程.en.srt"])
        precondition(matches(0, ["课程 - 2.zh.srt"]).isEmpty)
        precondition(matches(1, names) == ["课程 - 2.ass", "课程 - 2.zh.srt", "课程 - 2.mkv.ai.zh.srt"])
        precondition(matches(2, names) == ["课程 - 20.zh.vtt"])
        precondition(matches(0, ["课程.srt", "课程.en.srt", "课程.zh.srt"]) == ["课程.srt", "课程.zh.srt", "课程.en.srt"])
        precondition(matches(0, ["课程.mp4.ai.zh.srt", "课程.mkv.ai.zh.srt"]) == ["课程.mp4.ai.zh.srt"])
        for tag in ["【简中】", "（简体）", ".簡體中文", ".简体中文", ".繁體中文", ".中英雙語", ".简英双语", ".中文字幕",
                    "【普通话】", "【普通話】", "【国语】", "【國語】", "【粤语】", "【粵語】", "【簡中】", "【雙語】"] {
            let localized = "课程" + tag + ".srt"
            precondition(matches(0, ["课程.alt.ass", localized]).first == localized, tag)
        }
        precondition(matches(0, ["课程【第二部】.srt", "课程（2026）.zh.srt"]).isEmpty)
        let other = URL(fileURLWithPath: "/Shows/课程【简中】.mov")
        precondition(SPSubtitleAutoload.rankedMatches(videoFileName: "课程.mp4",
            candidates: ["课程【简中】.srt"], uiLanguage: "zh", mediaFiles: movies + [other]).isEmpty)
        let dubbed = URL(fileURLWithPath: "/Shows/课程【国语】.mkv")
        precondition(SPSubtitleAutoload.rankedMatches(videoFileName: "课程.mp4",
            candidates: ["课程【国语】.srt", "课程【国语】.zh.srt", "课程【国语】.mkv.ai.zh.srt"],
            uiLanguage: "zh", mediaFiles: movies + [dubbed]).isEmpty)
        precondition(SPSubtitleAutoload.rankedMatches(videoFileName: "课程.mp4", candidates: names,
                                                       uiLanguage: "zh", mediaFiles: movies, shouldCancel: { true }).isEmpty)
        let cues = ["1\r\n00:00:01,000 --> 00:00:04,000\r\nHello\r\n",
                    "WEBVTT\n\n00:01.000 --> 00:04.000\n你好\n",
                    "[Events]\nDialogue: 0,0:00:01.00,0:00:04.00,Default,,0,0,0,,你好"]
        for cue in cues {
            for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
                precondition(spExternalSubtitleText(cue.data(using: encoding)!) == cue, "Failed \(encoding)")
            }
        }
        print("PASS subtitle ownership, language ranking, cancellation and UTF-8/UTF-16/UTF-32 decoding")
    }
}

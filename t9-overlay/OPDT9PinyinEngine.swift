// SPDX-License-Identifier: BSD-2-Clause-Patent
// 原生中文 T9 九宫格拼音引擎 V4（联网云联想 + 自由组词 + 自学习词库）
// 特性：
//   - 联网云端整句拼音联想（www.google.cn/inputtools/request，国内直连 ~60ms HTTP/2 复用）
//     配合 Beam Search Top-3 拼音假说并发打分，日常口语长句（如“今天天气怎么样”“在干嘛”“我不知道怎么办”）秒出！
//   - 联网下一词连续预测（www.baidu.com/sugrec + 本地口语接续，选完词后自动推荐后续日常字词句）
//   - 密码框自动严格禁用联网，断网/超时静默无缝回退本地 18.8 万词库
//   - 跨段音节 & 单声母自由过滤 + 首字前排保底 + 自动造词永久记忆 (t9_user_phrases.json)

import Foundation

public struct OPDT9Candidate: Equatable, Sendable {
    public let text: String
    public let pinyin: String
    /// 选中后从 rawInput 中需要消耗掉的字符数（0 表示下一词联想候选，不消耗 rawInput）
    public let consumedRawCount: Int
    /// 选中后消耗掉的已锁定音节数
    public let consumedLockedCount: Int
    public let score: Int
    public let isFollowUp: Bool
    public let isCloud: Bool
}

public struct OPDT9SyllableOption: Equatable, Sendable {
    public let displayLabel: String
    public let syllable: String
    public let digitCount: Int
    public let autoLockPrefixSyllable: String?
    public let autoLockPrefixRawLen: Int
    public let isInitialPrefix: Bool
    public let isLocked: Bool
    public let weight: Int
}

public struct OPDT9QueryResult: Equatable, Sendable {
    public let preedit: String
    public let candidates: [OPDT9Candidate]
    public let syllables: [OPDT9SyllableOption]
    /// 仅在存在未上屏数字串时为 true（纯下一词联想时为 false，以免干扰退格/空格/左侧标点）
    public let isComposing: Bool
    public let isShowingFollowUp: Bool

    public static let empty = OPDT9QueryResult(
        preedit: "", candidates: [], syllables: [], isComposing: false, isShowingFollowUp: false
    )
}

private struct OPDT9DictEntry: Sendable {
    let digits: String
    let pinyin: String
    let word: String
    let freq: Int
    let isSingle: Bool
}

private struct OPDT9UserPhrase: Codable, Sendable {
    let digits: String
    let pinyin: String
    let word: String
    var count: Int
}

private struct OPDT9LockedPart: Equatable {
    let syllable: String
    let rawLen: Int
    let isInitialPrefix: Bool
}

private struct OPDT9CloudItem: Sendable {
    let text: String
    let pinyin: String
    let matchedChars: Int
    let totalQueryChars: Int
    let rank: Int
}

@MainActor
public final class OPDT9PinyinEngine {
    private static let charToDigit: [Character: Character] = [
        "a": "2", "b": "2", "c": "2",
        "d": "3", "e": "3", "f": "3",
        "g": "4", "h": "4", "i": "4",
        "j": "5", "k": "5", "l": "5",
        "m": "6", "n": "6", "o": "6",
        "p": "7", "q": "7", "r": "7", "s": "7",
        "t": "8", "u": "8", "v": "8",
        "w": "9", "x": "9", "y": "9", "z": "9",
    ]

    // 高频日常口语本地瞬时下一词接续表（0ms 立即出，云端结果回来后追加融合）
    private static let localFollowUps: [String: [String]] = [
        "你": ["好", "们", "在干嘛", "有空吗", "在哪", "说", "看", "觉得", "要"],
        "我": ["们", "也", "想", "觉得", "不知道", "现在", "已经", "可以", "刚"],
        "他": ["们", "说", "现在", "已经", "也", "在"],
        "她": ["们", "说", "现在", "已经", "也", "在"],
        "今": ["天", "晚", "年"],
        "今天": ["天气", "晚上", "下午", "怎么", "有空吗", "真好", "很忙", "休息"],
        "明天": ["见", "天气", "上午", "下午", "晚上", "去", "有空吗"],
        "昨天": ["晚上", "下午", "去", "说", "的事"],
        "天气": ["怎么样", "真好", "不错", "很冷", "很热", "预报"],
        "吃饭": ["了吗", "了没", "去", "吧", "时间"],
        "在": ["干嘛", "哪", "家", "吗", "忙", "看", "外边"],
        "怎么": ["了", "办", "样", "回事", "说", "弄", "搞"],
        "什么": ["时候", "意思", "情况", "东西", "地方", "事"],
        "为": ["什么", "了"],
        "为什么": ["会", "不", "要", "这样", "这么"],
        "不": ["知道", "用了", "好意思", "行", "错", "太", "一样", "可能"],
        "好": ["的", "吧", "啊", "像", "看", "吃", "玩", "多了"],
        "没": ["事", "问题", "关系", "有", "时间", "看"],
        "可以": ["啊", "的", "吗", "了", "试试"],
        "晚安": ["好梦", "早点睡"],
        "早上": ["好", "起来"],
        "下班": ["了吗", "了", "后", "回家"],
        "回家": ["了吗", "了", "路上", "吃饭"],
        "小米": ["平板", "手机", "澎湃"],
        "九思": ["的", "平板", "你好"],
    ]

    private var validSyllables: Set<String> = []
    private var digitsToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    private var prefixToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    private var pinyinToSingles: [String: [(word: String, freq: Int)]] = [:]
    private var exactMap: [String: [OPDT9DictEntry]] = [:]
    private var abbrMap: [String: [OPDT9DictEntry]] = [:]

    private var userFreq: [String: Int] = [:]
    private var userPhrases: [String: OPDT9UserPhrase] = [:]

    public private(set) var isLoaded: Bool = false
    public private(set) var totalEntries: Int = 0

    /// 联网云联想开关（密码框会自动抑制）
    public var cloudEnabled: Bool = true
    public var suppressCloudForSecurity: Bool = false

    // 当前输入状态
    public private(set) var rawInput: String = ""
    private var lockedParts: [OPDT9LockedPart] = []
    private var sessionWords: [String] = []
    private var sessionPinyins: [String] = []

    // 跨次连续输入短语学习 + 下一词联想上下文
    private var prevCompletedWord: String = ""
    private var prevCompletedPinyin: String = ""
    private var prevCompletedTime: CFAbsoluteTime = 0
    private var recentSentenceTail: String = ""
    private var followUpWords: [String] = []

    // 联网云联想状态（持久 HTTP/2 URLSession + 防抖 + 内存缓存）
    private let cloudSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.8
        cfg.timeoutIntervalForResource = 2.5
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.waitsForConnectivity = false
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()
    private var cloudCache: [String: [OPDT9CloudItem]] = [:]
    private var cloudFollowUpCache: [String: [String]] = [:]
    private var activeCloudResults: [OPDT9CloudItem] = []
    private var activeCloudQueryKey: String = ""
    private var cloudDebounceWork: DispatchWorkItem?
    private var cloudRequestSeq: UInt64 = 0
    private var followUpRequestSeq: UInt64 = 0

    private var generation: UInt64 = 0
    public private(set) var currentResult: OPDT9QueryResult = .empty

    public var onStateChanged: ((OPDT9QueryResult, OPDCandidateSnapshot) -> Void)?

    private static let appSupportDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        let dir = base.appendingPathComponent("ShengTabletUI", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let userFreqURL = appSupportDir.appendingPathComponent("t9_user_freq.json")
    private let userPhrasesURL = appSupportDir.appendingPathComponent("t9_user_phrases.json")

    public init() {
        loadUserData()
        loadFallbackMinimalDict()
        loadDictionaryAsync()
    }

    // MARK: - 用户词频与自造词句持久化

    private func loadUserData() {
        if let data = try? Data(contentsOf: userFreqURL),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            userFreq = decoded
        }
        if let data = try? Data(contentsOf: userPhrasesURL),
           let list = try? JSONDecoder().decode([OPDT9UserPhrase].self, from: data) {
            for item in list {
                userPhrases["\(item.pinyin)|\(item.word)"] = item
            }
        }
    }

    private func saveUserDataAsync() {
        let freqCopy = userFreq
        let phrasesCopy = Array(userPhrases.values)
        let fURL = userFreqURL
        let pURL = userPhrasesURL
        DispatchQueue.global(qos: .utility).async {
            if let d1 = try? JSONEncoder().encode(freqCopy) {
                try? d1.write(to: fURL, options: .atomic)
            }
            if let d2 = try? JSONEncoder().encode(phrasesCopy) {
                try? d2.write(to: pURL, options: .atomic)
            }
        }
    }

    private func injectUserPhraseIntoIndex(_ item: OPDT9UserPhrase) {
        let entry = OPDT9DictEntry(
            digits: item.digits,
            pinyin: item.pinyin,
            word: item.word,
            freq: 2_500_000 + item.count * 200_000,
            isSingle: item.word.count == 1
        )
        var bucket = exactMap[item.digits] ?? []
        bucket.removeAll { $0.word == item.word && $0.pinyin == item.pinyin }
        bucket.insert(entry, at: 0)
        exactMap[item.digits] = bucket

        let syls = item.pinyin.split(separator: "'")
        if syls.count >= 2 && syls.count <= 4 {
            var abbr = ""
            var ok = true
            for s in syls {
                if let first = s.first, let d = Self.charToDigit[first] {
                    abbr.append(d)
                } else {
                    ok = false
                    break
                }
            }
            if ok {
                var ab = abbrMap[abbr] ?? []
                ab.removeAll { $0.word == item.word && $0.pinyin == item.pinyin }
                ab.insert(entry, at: 0)
                if ab.count > 28 { ab = Array(ab.prefix(28)) }
                abbrMap[abbr] = ab
            }
        }
    }

    private func saveUserPhrase(word: String, pinyin: String) {
        guard word.count >= 2 && word.count <= 10 else { return }
        let digits = Self.pinyinToDigits(pinyin)
        guard !digits.isEmpty else { return }
        let key = "\(pinyin)|\(word)"
        if var existing = userPhrases[key] {
            existing.count += 1
            userPhrases[key] = existing
            injectUserPhraseIntoIndex(existing)
        } else {
            let item = OPDT9UserPhrase(digits: digits, pinyin: pinyin, word: word, count: 1)
            userPhrases[key] = item
            injectUserPhraseIntoIndex(item)
        }
        userFreq[key, default: 0] += 2
        print("[sheng-t9] learned user phrase: \(word) (\(pinyin) / \(digits))")
        fflush(stdout)
        saveUserDataAsync()
    }

    private func recordLearnedPhraseIfNeeded() {
        defer {
            sessionWords.removeAll(keepingCapacity: true)
            sessionPinyins.removeAll(keepingCapacity: true)
        }
        guard sessionWords.count >= 2 else { return }
        let word = sessionWords.joined()
        let pinyin = sessionPinyins.joined(separator: "'")
        saveUserPhrase(word: word, pinyin: pinyin)
    }

    public func breakPhraseContext() {
        prevCompletedWord = ""
        prevCompletedPinyin = ""
        prevCompletedTime = 0
        recentSentenceTail = ""
        clearFollowUpSuggestions()
    }

    public func clearFollowUpSuggestions() {
        followUpRequestSeq &+= 1
        guard !followUpWords.isEmpty else { return }
        followUpWords.removeAll(keepingCapacity: true)
        if rawInput.isEmpty {
            recomputeAndNotify()
        }
    }

    // MARK: - 词库加载（零 Substring 分配 UTF-8 字节扫描）

    private func loadFallbackMinimalDict() {
        let seed: [(String, String, Int)] = [
            ("ni", "你", 3000000), ("hao", "好", 2800000), ("wo", "我", 3500000),
            ("de", "的", 5000000), ("shi", "是", 4000000), ("le", "了", 3800000),
            ("bu", "不", 3600000), ("zai", "在", 2600000), ("men", "们", 2000000),
            ("ni'hao", "你好", 500000), ("wo'men", "我们", 450000), ("xie'xie", "谢谢", 400000),
        ]
        var exact: [String: [OPDT9DictEntry]] = [:]
        var singles: [String: [(String, Int)]] = [:]
        for (py, w, f) in seed {
            let d = Self.pinyinToDigits(py)
            let isSingle = (w.count == 1)
            exact[d, default: []].append(OPDT9DictEntry(digits: d, pinyin: py, word: w, freq: f, isSingle: isSingle))
            if isSingle {
                singles[py, default: []].append((w, f))
            }
        }
        applyBuiltIndex(exact: exact, abbr: [:], singles: singles, total: seed.count)
    }

    private func loadDictionaryAsync() {
        let dictURL = Bundle.main.url(forResource: "t9_dict", withExtension: "txt")
            ?? URL(fileURLWithPath: "/Applications/ShengTabletUI.app/Contents/Resources/t9_dict.txt")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let data = try? Data(contentsOf: dictURL, options: .mappedIfSafe) else {
                print("[sheng-t9] failed to load t9_dict.txt from \(dictURL.path)")
                fflush(stdout)
                return
            }

            var exact: [String: [OPDT9DictEntry]] = [:]
            exact.reserveCapacity(140000)
            var abbr: [String: [OPDT9DictEntry]] = [:]
            abbr.reserveCapacity(16000)
            var singles: [String: [(String, Int)]] = [:]
            singles.reserveCapacity(450)
            var count = 0

            var asciiToDigit = [UInt8](repeating: 0, count: 128)
            for (ch, dig) in Self.charToDigit {
                if let a = ch.asciiValue, let d = dig.asciiValue {
                    asciiToDigit[Int(a)] = d
                }
            }

            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                let totalLen = rawBuf.count
                var pos = 0
                var abbrBytes = [UInt8]()
                abbrBytes.reserveCapacity(6)

                while pos < totalLen {
                    let lineStart = pos
                    var tab1 = -1, tab2 = -1, tab3 = -1
                    while pos < totalLen && base[pos] != 0x0A {
                        if base[pos] == 0x09 {
                            if tab1 < 0 { tab1 = pos }
                            else if tab2 < 0 { tab2 = pos }
                            else if tab3 < 0 { tab3 = pos }
                        }
                        pos += 1
                    }
                    var lineEnd = pos
                    if lineEnd > lineStart && base[lineEnd - 1] == 0x0D {
                        lineEnd -= 1
                    }
                    if pos < totalLen { pos += 1 }

                    guard tab1 > lineStart && tab2 > tab1 && tab3 > tab2 && lineEnd > tab3 else { continue }

                    var freq = 0
                    var i = tab3 + 1
                    while i < lineEnd {
                        let b = base[i]
                        if b >= 0x30 && b <= 0x39 {
                            freq = freq * 10 + Int(b - 0x30)
                        }
                        i += 1
                    }
                    if freq <= 0 { freq = 1 }

                    let digits = String(decoding: UnsafeBufferPointer(start: base + lineStart, count: tab1 - lineStart), as: UTF8.self)
                    let py = String(decoding: UnsafeBufferPointer(start: base + tab1 + 1, count: tab2 - tab1 - 1), as: UTF8.self)
                    let word = String(decoding: UnsafeBufferPointer(start: base + tab2 + 1, count: tab3 - tab2 - 1), as: UTF8.self)

                    let isSingle = (word.count == 1)
                    let entry = OPDT9DictEntry(digits: digits, pinyin: py, word: word, freq: freq, isSingle: isSingle)
                    exact[digits, default: []].append(entry)
                    count += 1

                    if isSingle {
                        singles[py, default: []].append((word, freq))
                    } else if freq >= 4000 {
                        abbrBytes.removeAll(keepingCapacity: true)
                        var sylCount = 0
                        var atStart = true
                        var ok = true
                        var pIdx = tab1 + 1
                        while pIdx < tab2 {
                            let b = base[pIdx]
                            if b == 0x27 {
                                atStart = true
                            } else if atStart {
                                sylCount += 1
                                if sylCount > 4 { ok = false; break }
                                if b < 128 && asciiToDigit[Int(b)] != 0 {
                                    abbrBytes.append(asciiToDigit[Int(b)])
                                } else {
                                    ok = false; break
                                }
                                atStart = false
                            }
                            pIdx += 1
                        }
                        if ok && sylCount >= 2 && sylCount <= 4 {
                            let abbrDigits = String(decoding: abbrBytes, as: UTF8.self)
                            abbr[abbrDigits, default: []].append(entry)
                        }
                    }
                }
            }

            for (k, arr) in abbr {
                let sorted = arr.sorted { $0.freq > $1.freq }
                abbr[k] = sorted.count > 24 ? Array(sorted.prefix(24)) : sorted
            }
            for (k, arr) in singles {
                if arr.count > 1 {
                    singles[k] = arr.sorted { $0.1 > $1.1 }
                }
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyBuiltIndex(exact: exact, abbr: abbr, singles: singles, total: count)
                self.isLoaded = true
                print(String(format: "[sheng-t9] loaded t9_dict.txt entries=%d userPhrases=%d syllables=%d ms=%.1f",
                             count, self.userPhrases.count, self.validSyllables.count, elapsedMs))
                fflush(stdout)
                if !self.rawInput.isEmpty {
                    self.recomputeAndNotify(triggerCloud: true)
                }
            }
        }
    }

    private func applyBuiltIndex(
        exact: [String: [OPDT9DictEntry]],
        abbr: [String: [OPDT9DictEntry]],
        singles: [String: [(String, Int)]],
        total: Int
    ) {
        self.exactMap = exact
        self.abbrMap = abbr
        self.pinyinToSingles = singles
        self.validSyllables = Set(singles.keys)
        self.totalEntries = total

        for item in userPhrases.values {
            injectUserPhraseIntoIndex(item)
        }

        var d2s: [String: [(String, Int)]] = [:]
        var p2s: [String: [(String, Int)]] = [:]
        for (syl, chars) in singles {
            let f1 = chars.count > 0 ? chars[0].1 : 1
            let f2 = chars.count > 1 ? chars[1].1 : 0
            let f3 = chars.count > 2 ? chars[2].1 : 0
            let w = f1 * 3 + f2 + f3 / 2
            let d = Self.pinyinToDigits(syl)
            d2s[d, default: []].append((syl, w))

            var idx = d.startIndex
            while idx < d.endIndex {
                idx = d.index(after: idx)
                let pref = String(d[..<idx])
                p2s[pref, default: []].append((syl, w))
            }
        }
        for (k, arr) in d2s {
            d2s[k] = arr.sorted { $0.1 > $1.1 }
        }
        for (k, arr) in p2s {
            p2s[k] = arr.sorted { $0.1 > $1.1 }
        }
        self.digitsToSyllables = d2s
        self.prefixToSyllables = p2s
    }

    private static func pinyinToDigits(_ py: String) -> String {
        var out = ""
        out.reserveCapacity(py.count)
        for ch in py {
            if let d = charToDigit[ch] {
                out.append(d)
            }
        }
        return out
    }

    // MARK: - 用户输入操作

    public var isComposing: Bool { !rawInput.isEmpty }
    public var hasActiveCandidates: Bool { !rawInput.isEmpty || !followUpWords.isEmpty }

    public func appendDigit(_ digit: Character) {
        guard digit >= "2" && digit <= "9" else { return }
        guard rawInput.count < 28 else { return }
        followUpWords.removeAll(keepingCapacity: true)
        followUpRequestSeq &+= 1
        rawInput.append(digit)
        recomputeAndNotify(triggerCloud: true)
    }

    public func appendSeparator() {
        guard !rawInput.isEmpty, rawInput.last != "'" else { return }
        rawInput.append("'")
        recomputeAndNotify(triggerCloud: true)
    }

    @discardableResult
    public func backspace() -> Bool {
        guard !rawInput.isEmpty else {
            sessionWords.removeAll(keepingCapacity: true)
            sessionPinyins.removeAll(keepingCapacity: true)
            breakPhraseContext()
            return false
        }
        if let last = lockedParts.last, last.isInitialPrefix {
            lockedParts.removeLast()
            recomputeAndNotify(triggerCloud: true)
            return true
        }
        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        if rawInput.count <= lockedTotal, !lockedParts.isEmpty {
            lockedParts.removeLast()
        } else {
            rawInput.removeLast()
            while lockedParts.reduce(0, { $0 + $1.rawLen }) > rawInput.count, !lockedParts.isEmpty {
                lockedParts.removeLast()
            }
        }
        if rawInput.isEmpty {
            sessionWords.removeAll(keepingCapacity: true)
            sessionPinyins.removeAll(keepingCapacity: true)
            activeCloudResults.removeAll(keepingCapacity: true)
            activeCloudQueryKey = ""
        }
        recomputeAndNotify(triggerCloud: !rawInput.isEmpty)
        return true
    }

    public func clear() {
        sessionWords.removeAll(keepingCapacity: true)
        sessionPinyins.removeAll(keepingCapacity: true)
        activeCloudResults.removeAll(keepingCapacity: true)
        activeCloudQueryKey = ""
        cloudDebounceWork?.cancel()
        cloudRequestSeq &+= 1
        breakPhraseContext()
        guard !rawInput.isEmpty || !lockedParts.isEmpty else { return }
        rawInput = ""
        lockedParts.removeAll()
        recomputeAndNotify(triggerCloud: false)
    }

    public func toggleSyllable(_ option: OPDT9SyllableOption) {
        if option.isLocked {
            if let idx = lockedParts.lastIndex(where: { $0.syllable == option.syllable }) {
                lockedParts.removeSubrange(idx...)
                recomputeAndNotify(triggerCloud: true)
            }
            return
        }

        if let last = lockedParts.last, last.isInitialPrefix {
            lockedParts.removeLast()
        }
        if let autoPrefix = option.autoLockPrefixSyllable, option.autoLockPrefixRawLen > 0 {
            lockedParts.append(OPDT9LockedPart(
                syllable: autoPrefix,
                rawLen: option.autoLockPrefixRawLen,
                isInitialPrefix: false
            ))
        }

        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        let remStart = rawInput.index(rawInput.startIndex, offsetBy: min(lockedTotal, rawInput.count))
        var rem = rawInput[remStart...]
        var skipSep = 0
        while rem.first == "'" {
            rem = rem.dropFirst()
            skipSep += 1
        }

        if option.isInitialPrefix {
            lockedParts.append(OPDT9LockedPart(syllable: option.syllable, rawLen: 0, isInitialPrefix: true))
        } else {
            let consume = min(option.digitCount, rem.count)
            guard consume > 0 else { return }
            lockedParts.append(OPDT9LockedPart(syllable: option.syllable, rawLen: skipSep + consume, isInitialPrefix: false))
        }
        recomputeAndNotify(triggerCloud: true)
    }

    public func selectCandidate(at index: Int) -> String? {
        guard index >= 0 && index < currentResult.candidates.count else { return nil }
        let cand = currentResult.candidates[index]

        // 情况 1：用户点击了“下一词云联想”词条（rawInput 为空）
        if cand.isFollowUp {
            let text = cand.text
            recentSentenceTail = String((recentSentenceTail + text).suffix(6))
            // 同步更新跨词自学习上下文
            prevCompletedWord = ""
            prevCompletedPinyin = ""
            triggerFollowUpSuggestions(after: text)
            return text
        }

        // 情况 2：正常 T9 候选词选词
        let ukey = "\(cand.pinyin)|\(cand.text)"
        userFreq[ukey, default: 0] += 1

        // 如果是云端整句直接命中且词库里尚无此词，顺手记入本地自学习词库，下次离线也能 0ms 秒出！
        if cand.isCloud && cand.text.count >= 2 && cand.text.count <= 10 && !cand.pinyin.isEmpty {
            saveUserPhrase(word: cand.text, pinyin: cand.pinyin)
        }

        sessionWords.append(cand.text)
        sessionPinyins.append(cand.pinyin)

        let consumed = min(cand.consumedRawCount, rawInput.count)
        if consumed >= rawInput.count {
            rawInput = ""
            lockedParts.removeAll()
            activeCloudResults.removeAll(keepingCapacity: true)
            activeCloudQueryKey = ""
            cloudDebounceWork?.cancel()
            cloudRequestSeq &+= 1

            let now = CFAbsoluteTimeGetCurrent()
            let completedText: String
            if sessionWords.count >= 2 {
                completedText = sessionWords.joined()
                let fullPy = sessionPinyins.joined(separator: "'")
                recordLearnedPhraseIfNeeded()
                prevCompletedWord = completedText
                prevCompletedPinyin = fullPy
                prevCompletedTime = now
            } else {
                completedText = cand.text
                if !prevCompletedWord.isEmpty && (now - prevCompletedTime) <= 6.0 {
                    let combinedWord = prevCompletedWord + cand.text
                    let combinedPy = "\(prevCompletedPinyin)'\(cand.pinyin)"
                    if combinedWord.count >= 2 && combinedWord.count <= 6 {
                        saveUserPhrase(word: combinedWord, pinyin: combinedPy)
                    }
                }
                prevCompletedWord = cand.text
                prevCompletedPinyin = cand.pinyin
                prevCompletedTime = now
                sessionWords.removeAll(keepingCapacity: true)
                sessionPinyins.removeAll(keepingCapacity: true)
                saveUserDataAsync()
            }
            recentSentenceTail = String((recentSentenceTail + cand.text).suffix(6))
            // 触发下一词连续联想（本地 0ms + 百度云端异步补全）
            triggerFollowUpSuggestions(after: completedText)
        } else {
            let cutIdx = rawInput.index(rawInput.startIndex, offsetBy: consumed)
            var rest = String(rawInput[cutIdx...])
            while rest.first == "'" { rest.removeFirst() }
            rawInput = rest
            if cand.consumedLockedCount >= lockedParts.count {
                lockedParts.removeAll()
            } else if cand.consumedLockedCount > 0 {
                lockedParts.removeFirst(cand.consumedLockedCount)
            }
            while let first = lockedParts.first, first.isInitialPrefix {
                lockedParts.removeFirst()
            }
            activeCloudResults.removeAll(keepingCapacity: true)
            activeCloudQueryKey = ""
            saveUserDataAsync()
            recomputeAndNotify(triggerCloud: true)
        }
        return cand.text
    }

    public func commitRawPreedit() -> String? {
        if rawInput.isEmpty {
            clearFollowUpSuggestions()
            return nil
        }
        let text = currentResult.preedit.isEmpty ? rawInput : currentResult.preedit.replacingOccurrences(of: "'", with: "")
        clear()
        return text
    }

    public func makeSnapshot(from res: OPDT9QueryResult) -> OPDCandidateSnapshot {
        guard res.isComposing || res.isShowingFollowUp else { return .empty }
        return OPDCandidateSnapshot(
            isComposing: true,
            isAsciiMode: false,
            preedit: res.preedit,
            caretIndex: res.preedit.count,
            candidates: res.candidates.map(\.text),
            highlightedIndex: 0,
            page: 0,
            isLastPage: true,
            generation: generation
        )
    }

    // MARK: - 联网云端拼音联想（Google.cn Input Tools + Beam Search 多假说）

    private func scheduleCloudQueryIfNeeded(fullLocked: [OPDT9LockedPart], activeInitialFilter: String?, remRaw: String) {
        cloudDebounceWork?.cancel()
        guard cloudEnabled && !suppressCloudForSecurity else { return }
        let pureAll = rawInput.filter { $0 >= "2" && $0 <= "9" }
        // 至少 3 位数字才发起云端整句联想（1-2 位本地已瞬时覆盖）
        guard pureAll.count >= 3 else { return }

        let queryKey = "\(rawInput)|\(lockedParts.map { $0.syllable + ($0.isInitialPrefix ? "*" : "") }.joined(separator: ","))"
        if let cached = cloudCache[queryKey] {
            if activeCloudQueryKey != queryKey || activeCloudResults.count != cached.count {
                activeCloudQueryKey = queryKey
                activeCloudResults = cached
                recomputeAndNotify(triggerCloud: false)
            }
            return
        }

        // 用 Beam Search 生成当前输入最可能的 Top 3 拼音串（例如 92442662 -> zaihaoma / zaiganma / zaigaoma）
        let hypotheses = generateTopPinyinHypotheses(
            lockedPy: fullLocked.map(\.syllable),
            remRaw: remRaw,
            initialFilter: activeInitialFilter,
            limit: 3
        )
        guard !hypotheses.isEmpty else { return }

        cloudRequestSeq &+= 1
        let mySeq = cloudRequestSeq
        let capturedKey = queryKey

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.fetchGoogleCloudPinyin(hypotheses: hypotheses, queryKey: capturedKey, seq: mySeq)
        }
        cloudDebounceWork = work
        // 75ms 极短防抖：连击时不发废请求，停顿瞬间 60ms 内返回云端整句！
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075, execute: work)
    }

    /// Beam Search 计算当前 T9 串的 Top-K 最可能完整拼音假说（微秒级）
    private func generateTopPinyinHypotheses(lockedPy: [String], remRaw: String, initialFilter: String?, limit: Int) -> [String] {
        let lockedStr = lockedPy.joined()
        let chunks = remRaw.split(separator: "'").map(String.init)
        if chunks.isEmpty {
            return lockedStr.isEmpty ? [] : [lockedStr]
        }

        var beams: [(py: String, score: Int)] = [(lockedStr, 0)]
        let beamWidth = 5

        for (cIdx, chunk) in chunks.enumerated() {
            let chars = Array(chunk)
            let n = chars.count
            if n == 0 || n > 24 { return [] }

            // dp[pos] = 到达 pos 的 Top-K 拼音路径
            var dp = Array(repeating: [(py: String, score: Int)](), count: n + 1)
            dp[0] = beams

            for i in 0..<n {
                guard !dp[i].isEmpty else { continue }
                let maxStep = min(6, n - i)
                var anyMatched = false
                for step in stride(from: maxStep, through: 1, by: -1) {
                    let sub = String(chars[i..<(i + step)])
                    guard let list = digitsToSyllables[sub] else { continue }
                    let candidates: [(syllable: String, weight: Int)]
                    if cIdx == 0 && i == 0, let initF = initialFilter {
                        candidates = list.filter { $0.syllable.hasPrefix(initF) }
                    } else {
                        candidates = list
                    }
                    if candidates.isEmpty { continue }
                    anyMatched = true
                    // 每个音节位取最多 Top 3 候选音节参与束搜索（涵盖 ban/bao/cao/can 等！）
                    for (rank, item) in candidates.prefix(3).enumerated() {
                        let gain = step * 100_000 + min(item.weight / 250, 55_000) - 20_000 - rank * 8_000
                        for prev in dp[i] {
                            dp[i + step].append((prev.py + item.syllable, prev.score + gain))
                        }
                    }
                }
                // 尾段未输完前缀支持（例如 jintianti）
                if !anyMatched || i + maxStep == n {
                    let remSub = String(chars[i..<n])
                    if remSub.count <= 5, let plist = prefixToSyllables[remSub] {
                        let candidates = (cIdx == 0 && i == 0 && initialFilter != nil)
                            ? plist.filter { $0.syllable.hasPrefix(initialFilter!) }
                            : plist
                        for item in candidates.prefix(2) {
                            let shown = String(item.syllable.prefix(remSub.count))
                            let gain = remSub.count * 25_000 - 35_000
                            for prev in dp[i] {
                                dp[n].append((prev.py + shown, prev.score + gain))
                            }
                        }
                    }
                }
                // 兜底单声母推进（支持简拼如 zgm -> 在干吗）
                if !anyMatched {
                    let letters: [Character]
                    if cIdx == 0 && i == 0, let initF = initialFilter, let first = initF.first {
                        letters = [first]
                    } else {
                        letters = Array(Self.lettersForDigit(chars[i]).prefix(2))
                    }
                    for l in letters {
                        for prev in dp[i] {
                            dp[i + 1].append((prev.py + String(l), prev.score - 80_000))
                        }
                    }
                }
                // 剪枝后续状态
                for nextPos in (i + 1)...min(n, i + maxStep) {
                    if dp[nextPos].count > beamWidth {
                        dp[nextPos].sort { $0.score > $1.score }
                        dp[nextPos] = Array(dp[nextPos].prefix(beamWidth))
                    }
                }
            }
            beams = dp[n].sorted { $0.score > $1.score }
            if beams.count > beamWidth {
                beams = Array(beams.prefix(beamWidth))
            }
        }

        var seen = Set<String>()
        var out: [String] = []
        for b in beams {
            if !b.py.isEmpty && seen.insert(b.py).inserted {
                out.append(b.py)
                if out.count >= limit { break }
            }
        }
        return out
    }

    private func fetchGoogleCloudPinyin(hypotheses: [String], queryKey: String, seq: UInt64) {
        let session = self.cloudSession
        Task.detached(priority: .userInitiated) { [weak self] in
            var collected: [OPDT9CloudItem] = []

            await withTaskGroup(of: [OPDT9CloudItem].self) { group in
                for (hIdx, py) in hypotheses.enumerated() {
                    group.addTask {
                        guard let enc = py.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                              let url = URL(string: "https://www.google.cn/inputtools/request?text=\(enc)&itc=zh-t-i0-pinyin&num=6&cp=0&cs=1&ie=utf-8&oe=utf-8&app=demopage") else {
                            return []
                        }
                        do {
                            let (data, resp) = try await session.data(from: url)
                            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return [] }
                            return Self.parseGoogleInputToolsJSON(data, queryPy: py, hypothesisRank: hIdx)
                        } catch {
                            return []
                        }
                    }
                }
                for await batch in group {
                    collected.append(contentsOf: batch)
                }
            }

            // 完整整句优先 + 排位优先去重
            collected.sort { a, b in
                let aFull = (a.matchedChars >= a.totalQueryChars)
                let bFull = (b.matchedChars >= b.totalQueryChars)
                if aFull != bFull { return aFull }
                if a.matchedChars != b.matchedChars { return a.matchedChars > b.matchedChars }
                return a.rank < b.rank
            }
            var seen = Set<String>()
            var deduped: [OPDT9CloudItem] = []
            for item in collected {
                if seen.insert(item.text).inserted {
                    deduped.append(item)
                    if deduped.count >= 8 { break }
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.cloudCache.count > 400 {
                    self.cloudCache.removeAll(keepingCapacity: true)
                }
                self.cloudCache[queryKey] = deduped
                guard self.cloudRequestSeq == seq && !self.rawInput.isEmpty else { return }
                let curKey = "\(self.rawInput)|\(self.lockedParts.map { $0.syllable + ($0.isInitialPrefix ? "*" : "") }.joined(separator: ","))"
                guard curKey == queryKey else { return }
                self.activeCloudQueryKey = queryKey
                self.activeCloudResults = deduped
                if !deduped.isEmpty {
                    self.recomputeAndNotify(triggerCloud: false)
                }
            }
        }
    }

    private nonisolated static func parseGoogleInputToolsJSON(_ data: Data, queryPy: String, hypothesisRank: Int) -> [OPDT9CloudItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              root.count >= 2,
              (root[0] as? String) == "SUCCESS",
              let entries = root[1] as? [Any],
              let first = entries.first as? [Any],
              first.count >= 2,
              let words = first[1] as? [String] else {
            return []
        }
        let meta = (first.count >= 4) ? (first[3] as? [String: Any]) : nil
        let annotations = meta?["annotation"] as? [String] ?? []
        let matchedLens = meta?["matched_length"] as? [Int] ?? []

        var out: [OPDT9CloudItem] = []
        for (i, w) in words.enumerated() {
            // 只收包含汉字的合法中文候选（至少 2 字，单字本地词库更准）
            guard w.count >= 2 && w.unicodeScalars.allSatisfy({ $0.value >= 0x4E00 && $0.value <= 0x9FFF }) else { continue }
            let ann = (i < annotations.count) ? annotations[i].replacingOccurrences(of: " ", with: "'") : queryPy
            let mLen = (i < matchedLens.count) ? matchedLens[i] : queryPy.count
            // 过滤掉只匹配了极短前缀的碎词
            if mLen < min(queryPy.count, 4) { continue }
            out.append(OPDT9CloudItem(
                text: w,
                pinyin: ann,
                matchedChars: mLen,
                totalQueryChars: queryPy.count,
                rank: hypothesisRank * 10 + i
            ))
        }
        return out
    }

    // MARK: - 选词后「下一词连续云联想」（本地 0ms + 百度 sugrec 云端补全）

    private func triggerFollowUpSuggestions(after committedWord: String) {
        followUpRequestSeq &+= 1
        let mySeq = followUpRequestSeq

        // 1. 先 0ms 填充本地高频口语接续词
        var local: [String] = []
        if let list = Self.localFollowUps[committedWord] {
            local = list
        } else if let lastChar = committedWord.last, let list = Self.localFollowUps[String(lastChar)] {
            local = Array(list.prefix(6))
        }
        // 也从用户自造词里找以 committedWord 开头的高频后续片段！
        for up in userPhrases.values {
            if up.word.hasPrefix(committedWord) && up.word.count > committedWord.count {
                let tail = String(up.word.dropFirst(committedWord.count))
                if !tail.isEmpty && !local.contains(tail) {
                    local.insert(tail, at: 0)
                }
            }
        }
        followUpWords = Array(local.prefix(12))
        recomputeAndNotify(triggerCloud: false)

        // 2. 异步拉取百度 sugrec 云端日常短语后续预测（不阻塞、密码框禁用）
        guard cloudEnabled && !suppressCloudForSecurity else { return }
        let queryContext = recentSentenceTail.count >= 2 ? recentSentenceTail : committedWord
        guard queryContext.count >= 1 && queryContext.count <= 8 else { return }

        if let cached = cloudFollowUpCache[queryContext] {
            mergeFollowUpCloudWords(cached, seq: mySeq)
            return
        }

        let session = self.cloudSession
        Task.detached(priority: .utility) { [weak self] in
            guard let enc = queryContext.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://www.baidu.com/sugrec?prod=pc&wd=\(enc)") else {
                return
            }
            do {
                let (data, resp) = try await session.data(from: url)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
                let suffixes = Self.parseBaiduFollowUpJSON(data, prefix: queryContext)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if self.cloudFollowUpCache.count > 256 {
                        self.cloudFollowUpCache.removeAll(keepingCapacity: true)
                    }
                    self.cloudFollowUpCache[queryContext] = suffixes
                    self.mergeFollowUpCloudWords(suffixes, seq: mySeq)
                }
            } catch {
                // 静默忽略网络超时
            }
        }
    }

    private func mergeFollowUpCloudWords(_ cloudSuffixes: [String], seq: UInt64) {
        guard followUpRequestSeq == seq && rawInput.isEmpty && !cloudSuffixes.isEmpty else { return }
        var merged = followUpWords
        var seen = Set(merged)
        for s in cloudSuffixes {
            if seen.insert(s).inserted {
                merged.append(s)
            }
        }
        followUpWords = Array(merged.prefix(14))
        recomputeAndNotify(triggerCloud: false)
    }

    private nonisolated static func parseBaiduFollowUpJSON(_ data: Data, prefix: String) -> [String] {
        let noiseKeywords = [
            "英语", "英文", "翻译", "怎么说", "韩语", "日语", "粤语", "歌词", "电影", "视频",
            "官网", "登录", "入口", "完整版", "免费", "高清", "百度", "小说", "下载", "观看",
            "是什么意思", "下一句", "高情商", "幽默", "怎么回复", "回复", "表情包", "图片",
            "拼音", "造句", "组词", "近义词", "反义词", "票房", "演员", "结局", "剧情", "在线"
        ]
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["g"] as? [[String: Any]] else {
            return []
        }
        var out: [String] = []
        var seen = Set<String>()
        for item in list {
            guard let q = item["q"] as? String, q.hasPrefix(prefix), q.count > prefix.count else { continue }
            // 过滤搜索垃圾词
            if noiseKeywords.contains(where: { q.contains($0) }) { continue }
            let tail = String(q.dropFirst(prefix.count))
            // 只取纯净的 1~5 个连续汉字作为自然口语后续词
            var clean = ""
            for scalar in tail.unicodeScalars {
                if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF {
                    clean.unicodeScalars.append(scalar)
                    if clean.count >= 5 { break }
                } else {
                    break
                }
            }
            if clean.count >= 1 && clean.count <= 5 && seen.insert(clean).inserted {
                out.append(clean)
                if out.count >= 8 { break }
            }
        }
        return out
    }

    // MARK: - 核心查询 V4：本地 + 云端整句融合 + 跨段自由音节 + 首字保底

    private func recomputeAndNotify(triggerCloud: Bool = false) {
        generation &+= 1
        if rawInput.isEmpty {
            if !followUpWords.isEmpty {
                let cands = followUpWords.enumerated().map { idx, w in
                    OPDT9Candidate(
                        text: w,
                        pinyin: "",
                        consumedRawCount: 0,
                        consumedLockedCount: 0,
                        score: 1000 - idx,
                        isFollowUp: true,
                        isCloud: true
                    )
                }
                let res = OPDT9QueryResult(
                    preedit: "联想",
                    candidates: cands,
                    syllables: [],
                    isComposing: false,
                    isShowingFollowUp: true
                )
                currentResult = res
                onStateChanged?(res, makeSnapshot(from: res))
            } else {
                currentResult = .empty
                onStateChanged?(.empty, .empty)
            }
            return
        }

        var fullLocked: [OPDT9LockedPart] = []
        var activeInitialFilter: String? = nil
        for lp in lockedParts {
            if lp.isInitialPrefix { activeInitialFilter = lp.syllable }
            else { fullLocked.append(lp) }
        }
        let lockedTotal = fullLocked.reduce(0) { $0 + $1.rawLen }
        let remStart = rawInput.index(rawInput.startIndex, offsetBy: min(lockedTotal, rawInput.count))
        var remRaw = String(rawInput[remStart...])
        while remRaw.first == "'" { remRaw.removeFirst() }

        let res = computeQuery(fullLocked: fullLocked, activeInitialFilter: activeInitialFilter)
        currentResult = res
        onStateChanged?(res, makeSnapshot(from: res))

        if triggerCloud {
            scheduleCloudQueryIfNeeded(fullLocked: fullLocked, activeInitialFilter: activeInitialFilter, remRaw: remRaw)
        }
    }

    private func computeQuery(fullLocked: [OPDT9LockedPart], activeInitialFilter: String?) -> OPDT9QueryResult {
        let lockedTotal = fullLocked.reduce(0) { $0 + $1.rawLen }
        let remStart = rawInput.index(rawInput.startIndex, offsetBy: min(lockedTotal, rawInput.count))
        var remRaw = String(rawInput[remStart...])
        var leadingSeps = 0
        while remRaw.first == "'" {
            remRaw.removeFirst()
            leadingSeps += 1
        }

        let lockedPrefixPy = fullLocked.map(\.syllable)
        let pureAllDigits = rawInput.filter { $0 >= "2" && $0 <= "9" }
        let remPureDigits = remRaw.filter { $0 >= "2" && $0 <= "9" }
        let firstChunk = String(remRaw.prefix { $0 != "'" })

        let segmented = segmentPinyin(remRaw, initialFilter: activeInitialFilter)

        // 1. 左侧拼音音节栏（本段音节 + 跨段快捷音节 ·ban/·bao/·cao + 单声母 ·b…/·c…）
        var sylOptions: [OPDT9SyllableOption] = []
        if let lastAny = lockedParts.last {
            sylOptions.append(OPDT9SyllableOption(
                displayLabel: lastAny.isInitialPrefix ? "\(lastAny.syllable)…" : lastAny.syllable,
                syllable: lastAny.syllable,
                digitCount: lastAny.rawLen,
                autoLockPrefixSyllable: nil,
                autoLockPrefixRawLen: 0,
                isInitialPrefix: lastAny.isInitialPrefix,
                isLocked: true,
                weight: Int.max
            ))
        }

        if !firstChunk.isEmpty {
            var seenSyl = Set<String>()
            var curSegOpts: [OPDT9SyllableOption] = []
            let maxLen = min(6, firstChunk.count)
            for len in stride(from: maxLen, through: 1, by: -1) {
                let sub = String(firstChunk.prefix(len))
                if let list = digitsToSyllables[sub] {
                    for (syl, w) in list {
                        if let initF = activeInitialFilter, !syl.hasPrefix(initF) { continue }
                        if seenSyl.insert(syl).inserted {
                            let exactBonus = (len == firstChunk.count) ? 2_000_000 : 0
                            let lenBonus = len * 600_000
                            curSegOpts.append(OPDT9SyllableOption(
                                displayLabel: syl,
                                syllable: syl,
                                digitCount: len,
                                autoLockPrefixSyllable: nil,
                                autoLockPrefixRawLen: 0,
                                isInitialPrefix: false,
                                isLocked: false,
                                weight: exactBonus + lenBonus + min(w, 12_000_000) / 8
                            ))
                        }
                    }
                }
            }
            curSegOpts.sort { $0.weight > $1.weight }

            var nextSegOpts: [OPDT9SyllableOption] = []
            if activeInitialFilter == nil,
               let firstLen = segmented.firstSyllableLen,
               firstLen > 0, firstLen < firstChunk.count,
               let topFirstSyl = curSegOpts.first?.syllable {
                let secondChunk = String(firstChunk.dropFirst(firstLen))
                var seenNext = Set<String>()
                let maxNext = min(6, secondChunk.count)
                for len in stride(from: maxNext, through: 1, by: -1) {
                    let sub = String(secondChunk.prefix(len))
                    if let list = digitsToSyllables[sub] {
                        for (syl, w) in list {
                            if seenNext.insert(syl).inserted {
                                let exactBonus = (len == secondChunk.count) ? 1_500_000 : 0
                                nextSegOpts.append(OPDT9SyllableOption(
                                    displayLabel: "·\(syl)",
                                    syllable: syl,
                                    digitCount: len,
                                    autoLockPrefixSyllable: topFirstSyl,
                                    autoLockPrefixRawLen: leadingSeps + firstLen,
                                    isInitialPrefix: false,
                                    isLocked: false,
                                    weight: exactBonus + len * 400_000 + min(w, 12_000_000) / 10
                                ))
                            }
                        }
                    }
                }
                nextSegOpts.sort { $0.weight > $1.weight }
                if let secFirstDigit = secondChunk.first {
                    for l in Self.lettersForDigit(secFirstDigit) {
                        let s = String(l)
                        if !seenNext.contains(s) {
                            nextSegOpts.append(OPDT9SyllableOption(
                                displayLabel: "·\(s)…",
                                syllable: s,
                                digitCount: 0,
                                autoLockPrefixSyllable: topFirstSyl,
                                autoLockPrefixRawLen: leadingSeps + firstLen,
                                isInitialPrefix: true,
                                isLocked: false,
                                weight: 50
                            ))
                        }
                    }
                }
            }

            if !nextSegOpts.isEmpty {
                let topW = curSegOpts.first?.weight ?? 0
                let mainCur = curSegOpts.filter { $0.weight >= max(1, topW / 8) }
                let minorCur = curSegOpts.filter { $0.weight < max(1, topW / 8) }
                sylOptions.append(contentsOf: mainCur.prefix(2))
                sylOptions.append(contentsOf: nextSegOpts.prefix(8))
                sylOptions.append(contentsOf: minorCur.prefix(4))
            } else {
                sylOptions.append(contentsOf: curSegOpts.prefix(10))
                if activeInitialFilter == nil, let firstDigit = firstChunk.first {
                    for l in Self.lettersForDigit(firstDigit) {
                        let s = String(l)
                        if !seenSyl.contains(s) {
                            sylOptions.append(OPDT9SyllableOption(
                                displayLabel: "\(s)…",
                                syllable: s,
                                digitCount: 0,
                                autoLockPrefixSyllable: nil,
                                autoLockPrefixRawLen: 0,
                                isInitialPrefix: true,
                                isLocked: false,
                                weight: 20
                            ))
                        }
                    }
                }
            }
            if sylOptions.count > 16 {
                sylOptions = Array(sylOptions.prefix(16))
            }
        }

        // 2. 多路候选召回（云端整句 + 本地词库 + Viterbi + 前缀 + 简拼 + 单字）
        var cands: [OPDT9Candidate] = []
        var seenWords = Set<String>()

        func matchesConstraints(_ entryPinyin: String) -> Bool {
            let esyls = entryPinyin.split(separator: "'").map(String.init)
            if !lockedPrefixPy.isEmpty {
                guard esyls.count >= lockedPrefixPy.count else { return false }
                for i in 0..<lockedPrefixPy.count {
                    if esyls[i] != lockedPrefixPy[i] { return false }
                }
            }
            if let initF = activeInitialFilter {
                guard esyls.count > lockedPrefixPy.count else { return false }
                if !esyls[lockedPrefixPy.count].hasPrefix(initF) { return false }
            }
            return true
        }

        func addCand(text: String, py: String, consumedRaw: Int, consumedLocked: Int, baseScore: Int, isCloud: Bool = false) {
            guard seenWords.insert(text).inserted else { return }
            let ukey = "\(py)|\(text)"
            let phraseBoost = (userPhrases[ukey]?.count ?? 0) * 1_100_000
            let freqBoost = (userFreq[ukey] ?? 0) * 700_000
            cands.append(OPDT9Candidate(
                text: text,
                pinyin: py,
                consumedRawCount: consumedRaw,
                consumedLockedCount: consumedLocked,
                score: baseScore + phraseBoost + freqBoost,
                isFollowUp: false,
                isCloud: isCloud
            ))
        }

        // 2a. 联网云端整句候选优先注入（若当前输入匹配云端缓存结果）
        let curCloudKey = "\(rawInput)|\(lockedParts.map { $0.syllable + ($0.isInitialPrefix ? "*" : "") }.joined(separator: ","))"
        if activeCloudQueryKey == curCloudKey && !activeCloudResults.isEmpty {
            for (idx, item) in activeCloudResults.enumerated() {
                guard matchesConstraints(item.pinyin) else { continue }
                let isFull = (item.matchedChars >= item.totalQueryChars)
                // 完整云端整句（如「今天天气怎么样」「我不知道怎么办」「在干吗」）给予顶级权重！
                let cloudScore = isFull ? (2_400_000 - idx * 85_000) : (1_450_000 - idx * 60_000)
                let consumeLen = isFull ? rawInput.count : min(item.matchedChars, rawInput.count)
                addCand(
                    text: item.text,
                    py: item.pinyin,
                    consumedRaw: consumeLen,
                    consumedLocked: isFull ? lockedParts.count : 0,
                    baseScore: cloudScore,
                    isCloud: true
                )
            }
        }

        let hasManualSep = remRaw.contains("'")

        // 2b. 本地全长精确匹配（含用户自造词 + 多拼音路径多样性保底）
        if !pureAllDigits.isEmpty, let exactList = exactMap[pureAllDigits] {
            var perPinyinCount: [String: Int] = [:]
            for e in exactList {
                guard matchesConstraints(e.pinyin) else { continue }
                if hasManualSep && !isSeparatorCompatible(entryPinyin: e.pinyin, raw: rawInput) { continue }
                let pc = perPinyinCount[e.pinyin, default: 0]
                perPinyinCount[e.pinyin] = pc + 1
                let diversityBonus = (pc < 3) ? (220_000 - pc * 45_000) : 0
                let base = e.isSingle ? 680_000 : 1_650_000
                addCand(
                    text: e.word,
                    py: e.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: base + diversityBonus + min(e.freq, 2_500_000) / 2
                )
            }
        }

        // 2c. Viterbi 自由拼词
        if (lockedPrefixPy.count + segmented.syllables.count) >= 2 {
            let viterbiResults = viterbiCompose(lockedPy: lockedPrefixPy, remRaw: remRaw, initialFilter: activeInitialFilter)
            for (idx, vr) in viterbiResults.enumerated() {
                addCand(
                    text: vr.text,
                    py: vr.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: 1_250_000 - idx * 40_000 + min(vr.score, 200_000)
                )
            }
        }

        // 2d. 长串前缀多字词匹配
        if pureAllDigits.count >= 3 && activeInitialFilter == nil {
            let prefixes = rawPrefixesWithDigits(rawInput)
            for idx in stride(from: prefixes.count - 2, through: 0, by: -1) {
                let (pDigits, pRawLen) = prefixes[idx]
                if pRawLen < lockedTotal { break }
                if pDigits.count < 2 { break }
                if let list = exactMap[pDigits] {
                    var addedHere = 0
                    for e in list {
                        guard !e.isSingle else { continue }
                        guard matchesConstraints(e.pinyin) else { continue }
                        let lenBonus = pDigits.count * 50_000
                        addCand(
                            text: e.word,
                            py: e.pinyin,
                            consumedRaw: pRawLen,
                            consumedLocked: lockedParts.count,
                            baseScore: 720_000 + lenBonus + min(e.freq, 1_500_000) / 3
                        )
                        addedHere += 1
                        if addedHere >= 5 { break }
                    }
                    if addedHere > 0 && cands.count >= 26 { break }
                }
            }
        }

        // 2e. 简拼高频词组召回
        if lockedPrefixPy.isEmpty && activeInitialFilter == nil && !hasManualSep && pureAllDigits.count >= 2 && pureAllDigits.count <= 4 {
            if let abbrList = abbrMap[pureAllDigits] {
                for (i, e) in abbrList.prefix(10).enumerated() {
                    let abbrScore = 540_000 + min(e.freq, 1_500_000) / 4 - i * 10_000
                    addCand(
                        text: e.word,
                        py: e.pinyin,
                        consumedRaw: rawInput.count,
                        consumedLocked: 0,
                        baseScore: abbrScore
                    )
                }
            }
        }

        // 2f. 首段/单字召回（含首字前排保底）
        var promotedLeadSingles: [OPDT9Candidate] = []
        if !fullLocked.isEmpty {
            let firstL = fullLocked[0]
            if let list = pinyinToSingles[firstL.syllable] {
                for (i, (w, f)) in list.prefix(32).enumerated() {
                    let sc = (remPureDigits.isEmpty && fullLocked.count == 1 ? 950_000 : 380_000) + min(f, 2_000_000) / 3
                    if i < 2 && !seenWords.contains(w) && !remPureDigits.isEmpty {
                        promotedLeadSingles.append(OPDT9Candidate(
                            text: w, pinyin: firstL.syllable, consumedRawCount: firstL.rawLen,
                            consumedLockedCount: 1, score: sc, isFollowUp: false, isCloud: false
                        ))
                    }
                    addCand(text: w, py: firstL.syllable, consumedRaw: firstL.rawLen, consumedLocked: 1, baseScore: sc)
                }
            }
        } else {
            if firstChunk.count == 1, let list = prefixToSyllables[firstChunk] {
                var singlePool: [(String, String, Int)] = []
                for (syl, _) in list.prefix(18) {
                    if let initF = activeInitialFilter, !syl.hasPrefix(initF) { continue }
                    if let chars = pinyinToSingles[syl] {
                        for (w, f) in chars.prefix(5) {
                            singlePool.append((w, syl, f))
                        }
                    }
                }
                singlePool.sort { $0.2 > $1.2 }
                for (w, syl, f) in singlePool.prefix(40) {
                    addCand(text: w, py: syl, consumedRaw: leadingSeps + 1, consumedLocked: 0, baseScore: 280_000 + min(f, 2_000_000) / 2)
                }
            } else {
                if let bestFirst = segmented.firstSyllableLen, bestFirst > 0 {
                    let firstSub = String(firstChunk.prefix(bestFirst))
                    let firstSyls = (digitsToSyllables[firstSub] ?? []).filter { item in
                        guard let initF = activeInitialFilter else { return true }
                        return item.syllable.hasPrefix(initF)
                    }
                    for (sIdx, (syl, _)) in firstSyls.prefix(6).enumerated() {
                        let consumeLen = leadingSeps + syl.count
                        if let chars = pinyinToSingles[syl] {
                            for (cIdx, (w, f)) in chars.prefix(14).enumerated() {
                                let fairBonus = (cIdx < 4) ? (100_000 - sIdx * 8_000) : 0
                                let sc = 280_000 + fairBonus + min(f, 2_000_000) / 4
                                if sIdx == 0 && cIdx < 2 && bestFirst < firstChunk.count && !seenWords.contains(w) {
                                    promotedLeadSingles.append(OPDT9Candidate(
                                        text: w, pinyin: syl, consumedRawCount: consumeLen,
                                        consumedLockedCount: 0, score: sc, isFollowUp: false, isCloud: false
                                    ))
                                }
                                addCand(text: w, py: syl, consumedRaw: consumeLen, consumedLocked: 0, baseScore: sc)
                            }
                        }
                    }
                }
                if firstChunk.count <= 4, let prefList = prefixToSyllables[firstChunk] {
                    for (syl, _) in prefList.prefix(8) {
                        if let initF = activeInitialFilter, !syl.hasPrefix(initF) { continue }
                        if let chars = pinyinToSingles[syl] {
                            for (w, f) in chars.prefix(4) {
                                addCand(text: w, py: syl, consumedRaw: leadingSeps + firstChunk.count, consumedLocked: 0, baseScore: 150_000 + min(f, 2_000_000) / 5)
                            }
                        }
                    }
                }
            }
        }

        cands.sort { $0.score > $1.score }

        if !promotedLeadSingles.isEmpty && cands.count >= 5 {
            let lead = promotedLeadSingles[0]
            let alreadyInTop5 = cands.prefix(5).contains { $0.text == lead.text }
            if !alreadyInTop5 {
                cands.removeAll { $0.text == lead.text }
                cands.insert(lead, at: min(3, cands.count))
            }
        }

        if cands.count > 64 {
            cands = Array(cands.prefix(64))
        }

        var fallbackParts = lockedPrefixPy
        if let initF = activeInitialFilter, segmented.syllables.isEmpty {
            fallbackParts.append(initF)
        } else {
            fallbackParts.append(contentsOf: segmented.syllables)
        }
        let preedit: String
        if let top = cands.first, top.consumedRawCount == rawInput.count, !top.pinyin.isEmpty {
            preedit = top.pinyin
        } else {
            preedit = fallbackParts.isEmpty ? rawInput : fallbackParts.joined(separator: "'")
        }

        return OPDT9QueryResult(
            preedit: preedit,
            candidates: cands,
            syllables: sylOptions,
            isComposing: true,
            isShowingFollowUp: false
        )
    }

    private func viterbiCompose(lockedPy: [String], remRaw: String, initialFilter: String?) -> [(text: String, pinyin: String, score: Int)] {
        var results: [(String, String, Int)] = []

        var lockedWord = ""
        var lockedScore = 0
        for syl in lockedPy {
            if let top = pinyinToSingles[syl]?.first {
                lockedWord += top.word
                lockedScore += min(top.freq, 2_000_000) / 20
            } else {
                return []
            }
        }

        let remPure = remRaw.filter { $0 >= "2" && $0 <= "9" }
        if remPure.isEmpty {
            if lockedPy.count == 2,
               let l0 = pinyinToSingles[lockedPy[0]],
               let l1 = pinyinToSingles[lockedPy[1]] {
                let fullPy = lockedPy.joined(separator: "'")
                for a in l0.prefix(3) {
                    for b in l1.prefix(5) {
                        let sc = (min(a.freq, 2_000_000) + min(b.freq, 2_000_000)) / 22
                        results.append((a.word + b.word, fullPy, sc))
                    }
                }
                results.sort { $0.2 > $1.2 }
                return Array(results.prefix(8))
            }
            if !lockedWord.isEmpty {
                return [(lockedWord, lockedPy.joined(separator: "'"), lockedScore)]
            }
            return []
        }

        if lockedPy.count == 1,
           !remRaw.contains("'"),
           let sylList = digitsToSyllables[remPure],
           let l0 = pinyinToSingles[lockedPy[0]] {
            let filtered = sylList.filter { item in
                guard let initF = initialFilter else { return true }
                return item.syllable.hasPrefix(initF)
            }
            for (syl, _) in filtered.prefix(5) {
                if let l1 = pinyinToSingles[syl] {
                    let fullPy = "\(lockedPy[0])'\(syl)"
                    for a in l0.prefix(2) {
                        for b in l1.prefix(3) {
                            let sc = (min(a.freq, 2_000_000) + min(b.freq, 2_000_000)) / 25
                            results.append((a.word + b.word, fullPy, sc))
                        }
                    }
                }
            }
            results.sort { $0.2 > $1.2 }
            if !results.isEmpty {
                return Array(results.prefix(8))
            }
        }

        let chunks = remRaw.split(separator: "'").map(String.init)
        var builtText = lockedWord
        var builtPy = lockedPy
        var totalSc = lockedScore

        for (cIdx, chunk) in chunks.enumerated() {
            let chars = Array(chunk)
            let n = chars.count
            if n == 0 || n > 18 { return [] }

            var dp = Array(repeating: (score: Int.min / 4, prev: -1, word: "", py: ""), count: n + 1)
            dp[0] = (0, -1, "", "")

            for i in 0..<n {
                guard dp[i].score > Int.min / 8 else { continue }
                let maxStep = min(12, n - i)
                for step in stride(from: maxStep, through: 1, by: -1) {
                    let sub = String(chars[i..<(i + step)])
                    if let list = exactMap[sub] {
                        let best: OPDT9DictEntry?
                        if cIdx == 0 && i == 0, let initF = initialFilter {
                            best = list.first { $0.pinyin.hasPrefix(initF) }
                        } else {
                            best = list.first
                        }
                        if let best {
                            let wordBonus = best.isSingle ? 15_000 : (step * 45_000)
                            let sc = dp[i].score + wordBonus + min(best.freq, 2_000_000) / 40 - 12_000
                            if sc > dp[i + step].score {
                                dp[i + step] = (sc, i, best.word, best.pinyin)
                            }
                        }
                    }
                }
            }
            guard dp[n].prev >= 0 else { return [] }
            var segWords: [String] = []
            var segPys: [String] = []
            var cur = n
            while cur > 0 && dp[cur].prev >= 0 {
                segWords.append(dp[cur].word)
                segPys.append(dp[cur].py)
                cur = dp[cur].prev
            }
            builtText += segWords.reversed().joined()
            builtPy.append(contentsOf: segPys.reversed())
            totalSc += dp[n].score / 10
        }

        if !builtText.isEmpty {
            results.append((builtText, builtPy.joined(separator: "'"), max(0, totalSc)))
        }
        return results
    }

    private func rawPrefixesWithDigits(_ raw: String) -> [(digits: String, rawLen: Int)] {
        var res: [(String, Int)] = []
        var curDigits = ""
        var count = 0
        for ch in raw {
            count += 1
            if ch >= "2" && ch <= "9" {
                curDigits.append(ch)
                res.append((curDigits, count))
            }
        }
        return res
    }

    private func isSeparatorCompatible(entryPinyin: String, raw: String) -> Bool {
        let sylLens = entryPinyin.split(separator: "'").map(\.count)
        var boundaries = Set<Int>()
        var acc = 0
        for l in sylLens {
            acc += l
            boundaries.insert(acc)
        }
        var digitPos = 0
        for ch in raw {
            if ch == "'" {
                if digitPos > 0 && !boundaries.contains(digitPos) {
                    return false
                }
            } else if ch >= "2" && ch <= "9" {
                digitPos += 1
            }
        }
        return true
    }

    private func segmentPinyin(_ remRaw: String, initialFilter: String? = nil) -> (syllables: [String], firstSyllableLen: Int?) {
        if remRaw.isEmpty { return ([], nil) }
        let chunks = remRaw.split(separator: "'").map(String.init)
        var allSyls: [String] = []
        var firstLen: Int? = nil

        for (cIdx, chunk) in chunks.enumerated() {
            let chars = Array(chunk)
            let n = chars.count
            if n == 0 { continue }

            var dp = Array(repeating: (score: Int.min / 4, prev: -1, syl: ""), count: n + 1)
            dp[0] = (0, -1, "")

            for i in 0..<n {
                guard dp[i].score > Int.min / 8 else { continue }
                let maxStep = min(6, n - i)
                var matchedAny = false
                for step in stride(from: maxStep, through: 1, by: -1) {
                    let sub = String(chars[i..<(i + step)])
                    if let list = digitsToSyllables[sub] {
                        let chosen: (syllable: String, weight: Int)?
                        if cIdx == 0 && i == 0, let initF = initialFilter {
                            chosen = list.first { $0.syllable.hasPrefix(initF) }
                        } else {
                            chosen = list.first
                        }
                        if let top = chosen {
                            matchedAny = true
                            let gain = step * 100_000 + min(top.weight / 200, 60_000) - 20_000
                            let candScore = dp[i].score + gain
                            if candScore > dp[i + step].score {
                                dp[i + step] = (candScore, i, top.syllable)
                            }
                        }
                    }
                }
                if !matchedAny || i + maxStep == n {
                    let remSub = String(chars[i..<n])
                    if remSub.count <= 5, let plist = prefixToSyllables[remSub] {
                        let chosen: (syllable: String, weight: Int)?
                        if cIdx == 0 && i == 0, let initF = initialFilter {
                            chosen = plist.first { $0.syllable.hasPrefix(initF) }
                        } else {
                            chosen = plist.first
                        }
                        if let top = chosen {
                            let shown = String(top.syllable.prefix(remSub.count))
                            let candScore = dp[i].score + remSub.count * 20_000 - 40_000
                            if candScore > dp[n].score {
                                dp[n] = (candScore, i, shown)
                            }
                        }
                    }
                }
                let fallbackScore = dp[i].score - 100_000
                if fallbackScore > dp[i + 1].score {
                    let fallbackLetter = (cIdx == 0 && i == 0 && initialFilter != nil)
                        ? initialFilter!
                        : String(Self.lettersForDigit(chars[i]).first ?? chars[i])
                    dp[i + 1] = (fallbackScore, i, fallbackLetter)
                }
            }

            var path: [(String, Int)] = []
            var cur = n
            while cur > 0 && dp[cur].prev >= 0 {
                let prev = dp[cur].prev
                path.append((dp[cur].syl, cur - prev))
                cur = prev
            }
            path.reverse()
            if cIdx == 0, let first = path.first {
                firstLen = first.1
            }
            allSyls.append(contentsOf: path.map(\.0))
        }
        return (allSyls, firstLen)
    }

    private static func lettersForDigit(_ d: Character) -> [Character] {
        switch d {
        case "2": return ["a", "b", "c"]
        case "3": return ["d", "e", "f"]
        case "4": return ["g", "h", "i"]
        case "5": return ["j", "k", "l"]
        case "6": return ["m", "n", "o"]
        case "7": return ["p", "q", "r", "s"]
        case "8": return ["t", "u", "v"]
        case "9": return ["w", "x", "y", "z"]
        default:  return []
        }
    }
}

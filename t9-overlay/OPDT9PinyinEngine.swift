// SPDX-License-Identifier: BSD-2-Clause-Patent
// 原生中文 T9 九宫格拼音引擎 V3
// 特性：
//   - UTF-8 字节级极速加载（约 19 万高频词条 ~150ms 异步就绪）
//   - 跨段音节 & 单声母自由筛选：例如输入 96226，左侧既显示 wo/yo，也直接展示下一段 ·ban/·bao/·cao/·can/·b/·c，点一下即锁定过滤！
//   - 首字前排保底：多段输入时前排兼顾整词与首段高频单字（如「我」），点单字后保留剩余数字自由选后续字
//   - 自动造词永久记忆：自由分步拼出的任意词句（如 我+宝 -> 我宝、九+思+平+板 -> 九思平板）自动学会并持久化保存，下次直接首推！
//   - Viterbi 多路径整句拼词 + 多拼音路径多样性保底 + 简拼 + 本地词频记忆

import Foundation

public struct OPDT9Candidate: Equatable, Sendable {
    public let text: String
    public let pinyin: String
    /// 选中后从 rawInput 中需要消耗掉的字符数（含已锁定音节对应的位数与隔音符）
    public let consumedRawCount: Int
    /// 选中后消耗掉的已锁定音节数
    public let consumedLockedCount: Int
    public let score: Int
}

public struct OPDT9SyllableOption: Equatable, Sendable {
    /// 左侧栏显示的文本（本段显示如 "wo"/"ban"，跨第二段快捷锁定显示如 "·ban"/"·bao"/"·b"）
    public let displayLabel: String
    /// 实际锁定的音节或声母前缀（如 "wo"、"bao"、"b"）
    public let syllable: String
    /// 该音节本身占用的数字位数（若是单声母前缀，代表它约束的是当前段，不强行切走后面数字，仅记为 prefix 约束）
    public let digitCount: Int
    /// 若为跨段快捷选项（如在 96226 未锁首段时直接点 ·bao），需要先自动锁定的前置音节与位数
    public let autoLockPrefixSyllable: String?
    public let autoLockPrefixRawLen: Int
    /// 是否为单声母前缀过滤（如 "b"、"c"）
    public let isInitialPrefix: Bool
    public let isLocked: Bool
    public let weight: Int
}

public struct OPDT9QueryResult: Equatable, Sendable {
    public let preedit: String
    public let candidates: [OPDT9Candidate]
    public let syllables: [OPDT9SyllableOption]
    public let isComposing: Bool

    public static let empty = OPDT9QueryResult(preedit: "", candidates: [], syllables: [], isComposing: false)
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

    private var validSyllables: Set<String> = []
    private var digitsToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    private var prefixToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    private var pinyinToSingles: [String: [(word: String, freq: Int)]] = [:]
    private var exactMap: [String: [OPDT9DictEntry]] = [:]
    private var abbrMap: [String: [OPDT9DictEntry]] = [:]

    /// 本地单次选词频率：key = "\(pinyin)|\(word)" -> 次数
    private var userFreq: [String: Int] = [:]
    /// 本地自动学习的自由组合词句：key = "\(pinyin)|\(word)" -> 用户词条
    private var userPhrases: [String: OPDT9UserPhrase] = [:]

    public private(set) var isLoaded: Bool = false
    public private(set) var totalEntries: Int = 0

    // 当前组合状态
    public private(set) var rawInput: String = ""
    private var lockedParts: [OPDT9LockedPart] = []
    /// 当前同一串输入中用户分步选出的字/词缓冲（全部选完后自动合并学成新词条！）
    private var sessionWords: [String] = []
    private var sessionPinyins: [String] = []
    /// 跨次连续输入短语学习（如先选「我」再 5 秒内选「宝」，中间无标点/回车，也能自动记住「我宝」）
    private var prevCompletedWord: String = ""
    private var prevCompletedPinyin: String = ""
    private var prevCompletedTime: CFAbsoluteTime = 0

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

    /// 将用户词条合入内存索引，立即生效（无需重启）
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

        // 2~4 字用户词同时加入简拼索引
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

    /// 遇到标点、回车、空格或清空时断开连续造词上下文，避免把不相关的句子粘在一起
    public func breakPhraseContext() {
        prevCompletedWord = ""
        prevCompletedPinyin = ""
        prevCompletedTime = 0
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
                    self.recomputeAndNotify()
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

        // 重新合入全部本地用户自学习词句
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

    public func appendDigit(_ digit: Character) {
        guard digit >= "2" && digit <= "9" else { return }
        guard rawInput.count < 28 else { return }
        rawInput.append(digit)
        recomputeAndNotify()
    }

    public func appendSeparator() {
        guard !rawInput.isEmpty, rawInput.last != "'" else { return }
        rawInput.append("'")
        recomputeAndNotify()
    }

    @discardableResult
    public func backspace() -> Bool {
        guard !rawInput.isEmpty else {
            sessionWords.removeAll(keepingCapacity: true)
            sessionPinyins.removeAll(keepingCapacity: true)
            breakPhraseContext()
            return false
        }
        // 如果末尾锁定了一个单声母过滤（rawLen == 0），先撤销这个声母过滤
        if let last = lockedParts.last, last.isInitialPrefix {
            lockedParts.removeLast()
            recomputeAndNotify()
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
        }
        recomputeAndNotify()
        return true
    }

    public func clear() {
        sessionWords.removeAll(keepingCapacity: true)
        sessionPinyins.removeAll(keepingCapacity: true)
        breakPhraseContext()
        guard !rawInput.isEmpty || !lockedParts.isEmpty else { return }
        rawInput = ""
        lockedParts.removeAll()
        recomputeAndNotify()
    }

    /// 左侧栏点击音节或声母（支持：点击已锁定项解锁、点击本段音节/声母锁定、点击跨段快捷音节自动连锁两段！）
    public func toggleSyllable(_ option: OPDT9SyllableOption) {
        if option.isLocked {
            if let idx = lockedParts.lastIndex(where: { $0.syllable == option.syllable }) {
                lockedParts.removeSubrange(idx...)
                recomputeAndNotify()
            }
            return
        }

        // 先移除尾部临时单声母过滤（如果有），防止叠锁冲突
        if let last = lockedParts.last, last.isInitialPrefix {
            lockedParts.removeLast()
        }

        // 跨段快捷锁定（例如在 96226 未锁首段时直接点了 ·bao 或 ·b，自动先锁首段 wo 再锁 bao / b）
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
            // 单声母过滤：不消耗后续音节位数（rawLen = 0），只约束下一音节必须以该字母开头
            lockedParts.append(OPDT9LockedPart(syllable: option.syllable, rawLen: 0, isInitialPrefix: true))
        } else {
            let consume = min(option.digitCount, rem.count)
            guard consume > 0 else { return }
            lockedParts.append(OPDT9LockedPart(syllable: option.syllable, rawLen: skipSep + consume, isInitialPrefix: false))
        }
        recomputeAndNotify()
    }

    public func selectCandidate(at index: Int) -> String? {
        guard index >= 0 && index < currentResult.candidates.count else { return nil }
        let cand = currentResult.candidates[index]

        // 记录单次选中词频
        let ukey = "\(cand.pinyin)|\(cand.text)"
        userFreq[ukey, default: 0] += 1

        // 累加本次组合会话，用于自由组词自动学习
        sessionWords.append(cand.text)
        sessionPinyins.append(cand.pinyin)

        let consumed = min(cand.consumedRawCount, rawInput.count)
        if consumed >= rawInput.count {
            rawInput = ""
            lockedParts.removeAll()
            let now = CFAbsoluteTimeGetCurrent()
            if sessionWords.count >= 2 {
                let fullWord = sessionWords.joined()
                let fullPy = sessionPinyins.joined(separator: "'")
                recordLearnedPhraseIfNeeded()
                prevCompletedWord = fullWord
                prevCompletedPinyin = fullPy
                prevCompletedTime = now
            } else {
                // 单步选完：如果 6 秒内紧接着上一个短词（且合并后 2~6 字），也自动记住这个自由组合词！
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
            // 移除不再有效的单声母约束
            while let first = lockedParts.first, first.isInitialPrefix {
                lockedParts.removeFirst()
            }
            saveUserDataAsync()
        }
        recomputeAndNotify()
        return cand.text
    }

    public func commitRawPreedit() -> String? {
        guard !rawInput.isEmpty else { return nil }
        let text = currentResult.preedit.isEmpty ? rawInput : currentResult.preedit.replacingOccurrences(of: "'", with: "")
        clear()
        return text
    }

    public func makeSnapshot(from res: OPDT9QueryResult) -> OPDCandidateSnapshot {
        guard res.isComposing else { return .empty }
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

    // MARK: - 核心查询 V3：跨段自由选音节 + 单声母过滤 + 首字前排保底 + 自由组词

    private func recomputeAndNotify() {
        generation &+= 1
        if rawInput.isEmpty {
            currentResult = .empty
            onStateChanged?(.empty, .empty)
            return
        }
        let res = computeQuery()
        currentResult = res
        onStateChanged?(res, makeSnapshot(from: res))
    }

    private func computeQuery() -> OPDT9QueryResult {
        // 拆出：已完整锁定的音节 + 尾部可选单声母过滤 + 剩余未消耗数字串
        var fullLocked: [OPDT9LockedPart] = []
        var activeInitialFilter: String? = nil
        for lp in lockedParts {
            if lp.isInitialPrefix {
                activeInitialFilter = lp.syllable
            } else {
                fullLocked.append(lp)
            }
        }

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

        // 1. 先计算默认 DP 分词，知道首段长度和剩余第二段（用于生成跨段音节快捷选项！）
        let segmented = segmentPinyin(remRaw, initialFilter: activeInitialFilter)

        // 2. 构建左侧拼音音节栏（超自由：本段音节 + 跨段下一音节 ·ban/·bao/·cao + 单声母 ·b/·c！）
        var sylOptions: [OPDT9SyllableOption] = []
        // 2a. 已锁定的最后一项（点击即可撤销）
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

        // 2b. 当前未锁定首段的所有合法完整音节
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

            // 如果本段只有 1~2 个高频音节且后面还有未切分的第二段数字（例如 96226 = wo + 226），
            // 直接把第二段的全部合法音节（如 ·ban, ·bao, ·cao, ·can）和首字母（如 ·b, ·c）也摆到左侧栏！
            // 用户不用先锁 wo，直接一眼就能看到并点击 ·bao / ·ban / ·b / ·cao！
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
                // 再补上第二段首键对应的单声母快捷筛选（例如 2 -> ·b / ·c / ·a），满足用户直接按声母 b 筛词！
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

            // 组合左侧栏：仅保留本段主流高频音节（权重 >= 首选 1/8，防止 yo 等冷门音节霸占前 4 格），
            // 紧跟着直接展示第二段全部主流音节（如 96226 直接首屏露出 wo / ·ban / ·bao / ·cao / ·can / ·b…），再补本段其余音节！
            if !nextSegOpts.isEmpty {
                let topW = curSegOpts.first?.weight ?? 0
                let mainCur = curSegOpts.filter { $0.weight >= max(1, topW / 8) }
                let minorCur = curSegOpts.filter { $0.weight < max(1, topW / 8) }
                sylOptions.append(contentsOf: mainCur.prefix(2))
                sylOptions.append(contentsOf: nextSegOpts.prefix(8))
                sylOptions.append(contentsOf: minorCur.prefix(4))
            } else {
                sylOptions.append(contentsOf: curSegOpts.prefix(10))
                // 补上本段首键的单声母筛选（例如 226 没锁时也能点 b… / c… / a… 直接按声母过滤！）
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

        // 3. 多路候选词召回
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

        func addCand(text: String, py: String, consumedRaw: Int, consumedLocked: Int, baseScore: Int) {
            guard seenWords.insert(text).inserted else { return }
            let ukey = "\(py)|\(text)"
            let phraseBoost = (userPhrases[ukey]?.count ?? 0) * 900_000
            let freqBoost = (userFreq[ukey] ?? 0) * 700_000
            cands.append(OPDT9Candidate(
                text: text,
                pinyin: py,
                consumedRawCount: consumedRaw,
                consumedLockedCount: consumedLocked,
                score: baseScore + phraseBoost + freqBoost
            ))
        }

        let hasManualSep = remRaw.contains("'")

        // 3a. 全长精确匹配（含用户自学习词句 + 多拼音路径多样性保底！）
        if !pureAllDigits.isEmpty, let exactList = exactMap[pureAllDigits] {
            var perPinyinCount: [String: Int] = [:]
            for e in exactList {
                guard matchesConstraints(e.pinyin) else { continue }
                if hasManualSep && !isSeparatorCompatible(entryPinyin: e.pinyin, raw: rawInput) { continue }
                let pc = perPinyinCount[e.pinyin, default: 0]
                perPinyinCount[e.pinyin] = pc + 1
                let diversityBonus = (pc < 3) ? (220_000 - pc * 45_000) : 0
                let base = e.isSingle ? 680_000 : 1_600_000
                addCand(
                    text: e.word,
                    py: e.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: base + diversityBonus + min(e.freq, 2_500_000) / 2
                )
            }
        }

        // 3b. Viterbi 自由拼词（支持：未命中词库的任意生造词、锁定多音节/声母后的自由组合！）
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

        // 3c. 长串前缀多字词匹配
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
                    if addedHere > 0 && cands.count >= 24 { break }
                }
            }
        }

        // 3d. 简拼高频词组召回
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

        // 3e. 首段/单字召回（记录前 2 个最高频首字用于前排保底，方便用户随时点首字自由组词！）
        var promotedLeadSingles: [OPDT9Candidate] = []
        if !fullLocked.isEmpty {
            let firstL = fullLocked[0]
            if let list = pinyinToSingles[firstL.syllable] {
                for (i, (w, f)) in list.prefix(32).enumerated() {
                    let sc = (remPureDigits.isEmpty && fullLocked.count == 1 ? 950_000 : 380_000) + min(f, 2_000_000) / 3
                    if i < 2 && !seenWords.contains(w) && !remPureDigits.isEmpty {
                        promotedLeadSingles.append(OPDT9Candidate(text: w, pinyin: firstL.syllable, consumedRawCount: firstL.rawLen, consumedLockedCount: 1, score: sc))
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
                                    promotedLeadSingles.append(OPDT9Candidate(text: w, pinyin: syl, consumedRawCount: consumeLen, consumedLockedCount: 0, score: sc))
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

        // 4. 前排自由组词保底：当用户输入多段串（如 96226），若前 5 位全是整词，把最高频首字（如「我」）提至第 4 位，
        //    让用户一眼就能点「我」后自由接续后半段 226 (ban/bao/cao/can)！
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

        // 5. 智能 preedit 同步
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
            isComposing: true
        )
    }

    /// 自由拼词 Viterbi：支持锁定音节 + 单声母过滤 + 未锁定数字串的任意多路径组合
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
        // 情况 A：全部锁定（如锁定 wo + bao），自动给出多种高频自由二字组合（我保/我报/我包/我宝/我抱/卧包…）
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

        // 情况 B：锁定了 1 个音节 + 剩余恰好是 1 个合法音节串（例如锁 wo + 剩 226 + 可选声母 b）：
        // 为每个符合声母约束的合法第二音节生成最常用自由组合（如 我办/我保/我包/我宝/我草/我参）！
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

        // 情况 C：一般多段长句 DP 拼接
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

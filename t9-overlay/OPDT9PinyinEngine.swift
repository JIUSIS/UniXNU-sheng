// SPDX-License-Identifier: BSD-2-Clause-Patent
// 原生中文 T9 九宫格拼音引擎 V2
// 特性：
//   - UTF-8 字节级极速词库加载（约 19 万词条 300ms 级异步就绪，零主线程卡顿）
//   - 主打字加权音节排序（彻底修复 mi > ni 等高频字被冷门字累加反超的问题）
//   - 多拼音路径多样性保护（如 226 保底召回 ban/bao/cao/can，96226 保底召回 wo'cao/wo'ban/wo'bao）
//   - Viterbi 多路径整句/多音节自由组词（生僻词、长句、锁音节后均能完整拼词上屏）
//   - 全拼 + 简拼 + 左侧音节锁定 + 长句分段连续上屏 + 本地用户词频记忆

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
    public let syllable: String
    public let digitCount: Int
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
    /// T9 数字串 -> 该数字串对应的所有合法完整音节（按主打字加权降序）
    private var digitsToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    /// T9 数字串 -> 以该数字串为前缀的所有合法音节
    private var prefixToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    /// 准确完整拼音音节 -> 单字列表（按字频降序）
    private var pinyinToSingles: [String: [(word: String, freq: Int)]] = [:]
    /// 完整 T9 数字串 -> 词组/单字列表（按词频降序）
    private var exactMap: [String: [OPDT9DictEntry]] = [:]
    /// 简拼 T9 数字串（2~4 位首字母）-> 高频词组（每桶 Top 24）
    private var abbrMap: [String: [OPDT9DictEntry]] = [:]
    /// 本地用户自学习词频：key = "\(pinyin)|\(word)" -> 选中次数
    private var userFreq: [String: Int] = [:]

    public private(set) var isLoaded: Bool = false
    public private(set) var totalEntries: Int = 0

    // 当前组合状态
    public private(set) var rawInput: String = ""
    private var lockedParts: [(syllable: String, rawLen: Int)] = []
    private var generation: UInt64 = 0
    public private(set) var currentResult: OPDT9QueryResult = .empty

    public var onStateChanged: ((OPDT9QueryResult, OPDCandidateSnapshot) -> Void)?

    private let userFreqURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        let dir = base.appendingPathComponent("ShengTabletUI", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("t9_user_freq.json")
    }()

    public init() {
        loadUserFreq()
        loadFallbackMinimalDict()
        loadDictionaryAsync()
    }

    // MARK: - 词库加载（零 Substring 分配的 UTF-8 字节扫描）

    private func loadUserFreq() {
        guard let data = try? Data(contentsOf: userFreqURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return
        }
        userFreq = decoded
    }

    private func saveUserFreqAsync() {
        let copy = userFreq
        let url = userFreqURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(copy) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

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

            // ASCII 字节到 T9 数字映射表（极速简拼计算）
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
                    if pos < totalLen { pos += 1 } // skip '\n'

                    guard tab1 > lineStart && tab2 > tab1 && tab3 > tab2 && lineEnd > tab3 else { continue }

                    // 解析整数 freq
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
                        // 仅对较高频 2~4 字词建简拼索引
                        abbrBytes.removeAll(keepingCapacity: true)
                        var sylCount = 0
                        var atStart = true
                        var ok = true
                        var pIdx = tab1 + 1
                        while pIdx < tab2 {
                            let b = base[pIdx]
                            if b == 0x27 { // '\''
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

            // 桶内按词频排序（构建时已按频降序，此处仅作保底）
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
                print(String(format: "[sheng-t9] loaded t9_dict.txt entries=%d syllables=%d ms=%.1f",
                             count, self.validSyllables.count, elapsedMs))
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

        // 主打字加权音节权重：top1 * 3 + top2 + top3 / 2，彻底避免多冷门字累加压过 ni/hao/wo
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
        guard !rawInput.isEmpty else { return false }
        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        if rawInput.count <= lockedTotal, !lockedParts.isEmpty {
            lockedParts.removeLast()
        } else {
            rawInput.removeLast()
            while lockedParts.reduce(0, { $0 + $1.rawLen }) > rawInput.count, !lockedParts.isEmpty {
                lockedParts.removeLast()
            }
        }
        recomputeAndNotify()
        return true
    }

    public func clear() {
        guard !rawInput.isEmpty || !lockedParts.isEmpty else { return }
        rawInput = ""
        lockedParts.removeAll()
        recomputeAndNotify()
    }

    public func toggleSyllable(_ option: OPDT9SyllableOption) {
        if option.isLocked {
            if let idx = lockedParts.lastIndex(where: { $0.syllable == option.syllable }) {
                lockedParts.removeSubrange(idx...)
                recomputeAndNotify()
            }
            return
        }
        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        let remStart = rawInput.index(rawInput.startIndex, offsetBy: min(lockedTotal, rawInput.count))
        var rem = rawInput[remStart...]
        var skipSep = 0
        while rem.first == "'" {
            rem = rem.dropFirst()
            skipSep += 1
        }
        let consume = min(option.digitCount, rem.count)
        guard consume > 0 else { return }
        lockedParts.append((syllable: option.syllable, rawLen: skipSep + consume))
        recomputeAndNotify()
    }

    public func selectCandidate(at index: Int) -> String? {
        guard index >= 0 && index < currentResult.candidates.count else { return nil }
        let cand = currentResult.candidates[index]
        let ukey = "\(cand.pinyin)|\(cand.text)"
        userFreq[ukey, default: 0] += 1
        saveUserFreqAsync()

        let consumed = min(cand.consumedRawCount, rawInput.count)
        if consumed >= rawInput.count {
            rawInput = ""
            lockedParts.removeAll()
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

    // MARK: - 核心查询 V2：多路召回 + 多样性保护 + Viterbi 自由组词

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
        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        let remStart = rawInput.index(rawInput.startIndex, offsetBy: min(lockedTotal, rawInput.count))
        var remRaw = String(rawInput[remStart...])
        var leadingSeps = 0
        while remRaw.first == "'" {
            remRaw.removeFirst()
            leadingSeps += 1
        }

        let lockedPrefixPy = lockedParts.map(\.syllable)
        let pureAllDigits = rawInput.filter { $0 >= "2" && $0 <= "9" }
        let remPureDigits = remRaw.filter { $0 >= "2" && $0 <= "9" }

        // 1. 左侧拼音音节栏（始终展示：已锁定音节 + 当前待选首段的全部合法音节，含 c/z/s 等绝不漏掉）
        var sylOptions: [OPDT9SyllableOption] = []
        if let lastLocked = lockedParts.last {
            sylOptions.append(OPDT9SyllableOption(
                syllable: lastLocked.syllable,
                digitCount: lastLocked.rawLen,
                isLocked: true,
                weight: Int.max
            ))
        }

        let firstChunk = String(remRaw.prefix { $0 != "'" })
        if !firstChunk.isEmpty {
            var seenSyl = Set<String>()
            var collected: [OPDT9SyllableOption] = []
            let maxLen = min(6, firstChunk.count)
            for len in stride(from: maxLen, through: 1, by: -1) {
                let sub = String(firstChunk.prefix(len))
                if let list = digitsToSyllables[sub] {
                    for (syl, w) in list {
                        if seenSyl.insert(syl).inserted {
                            // 完整覆盖 firstChunk 或较长合法音节优先排前面
                            let exactBonus = (len == firstChunk.count) ? 2_000_000 : 0
                            let lenBonus = len * 600_000
                            collected.append(OPDT9SyllableOption(
                                syllable: syl,
                                digitCount: len,
                                isLocked: false,
                                weight: exactBonus + lenBonus + min(w, 12_000_000) / 8
                            ))
                        }
                    }
                }
            }
            if collected.isEmpty, let firstDigit = firstChunk.first {
                for l in Self.lettersForDigit(firstDigit) {
                    let s = String(l)
                    if seenSyl.insert(s).inserted {
                        collected.append(OPDT9SyllableOption(syllable: s, digitCount: 1, isLocked: false, weight: 10))
                    }
                }
            }
            collected.sort { $0.weight > $1.weight }
            sylOptions.append(contentsOf: collected.prefix(16))
        }

        // 2. DP 分词
        let segmented = segmentPinyin(remRaw)

        // 3. 多路候选词召回
        var cands: [OPDT9Candidate] = []
        var seenWords = Set<String>()

        func matchesLocked(_ entryPinyin: String) -> Bool {
            if lockedPrefixPy.isEmpty { return true }
            let esyls = entryPinyin.split(separator: "'").map(String.init)
            guard esyls.count >= lockedPrefixPy.count else { return false }
            for i in 0..<lockedPrefixPy.count {
                if esyls[i] != lockedPrefixPy[i] { return false }
            }
            return true
        }

        func addCand(text: String, py: String, consumedRaw: Int, consumedLocked: Int, baseScore: Int) {
            guard seenWords.insert(text).inserted else { return }
            let boost = (userFreq["\(py)|\(text)"] ?? 0) * 1_200_000
            cands.append(OPDT9Candidate(
                text: text,
                pinyin: py,
                consumedRawCount: consumedRaw,
                consumedLockedCount: consumedLocked,
                score: baseScore + boost
            ))
        }

        let hasManualSep = remRaw.contains("'")

        // 3a. 全长精确匹配（带多拼音路径多样性保护！）
        if !pureAllDigits.isEmpty, let exactList = exactMap[pureAllDigits] {
            var perPinyinCount: [String: Int] = [:]
            for e in exactList {
                guard matchesLocked(e.pinyin) else { continue }
                if hasManualSep && !isSeparatorCompatible(entryPinyin: e.pinyin, raw: rawInput) { continue }
                let pc = perPinyinCount[e.pinyin, default: 0]
                perPinyinCount[e.pinyin] = pc + 1
                // 每个不同拼音路径的前 3 个词/字给多样性加分，防止单一路（如 ban/bao）把 cao 挤出视野
                let diversityBonus = (pc < 3) ? (180_000 - pc * 35_000) : 0
                let base = e.isSingle ? 650_000 : 1_600_000
                addCand(
                    text: e.word,
                    py: e.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: base + diversityBonus + min(e.freq, 2_500_000) / 2
                )
            }
        }

        // 3b. Viterbi 整句 / 自由拼词（解决词库外新词、锁定多音节后的任意组合、长句连打！）
        if (lockedPrefixPy.count + segmented.syllables.count) >= 2 {
            let viterbiResults = viterbiCompose(lockedPy: lockedPrefixPy, remRaw: remRaw)
            for (idx, vr) in viterbiResults.enumerated() {
                addCand(
                    text: vr.text,
                    py: vr.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: 1_150_000 - idx * 45_000 + min(vr.score, 200_000)
                )
            }
        }

        // 3c. 长串前缀多字词匹配（选完前半截自动留后半截继续选）
        if pureAllDigits.count >= 3 {
            let prefixes = rawPrefixesWithDigits(rawInput)
            for idx in stride(from: prefixes.count - 2, through: 0, by: -1) {
                let (pDigits, pRawLen) = prefixes[idx]
                if pRawLen < lockedTotal { break }
                if pDigits.count < 2 { break }
                if let list = exactMap[pDigits] {
                    var addedHere = 0
                    for e in list {
                        guard !e.isSingle else { continue }
                        guard matchesLocked(e.pinyin) else { continue }
                        let lenBonus = pDigits.count * 50_000
                        addCand(
                            text: e.word,
                            py: e.pinyin,
                            consumedRaw: pRawLen,
                            consumedLocked: lockedParts.count,
                            baseScore: 700_000 + lenBonus + min(e.freq, 1_500_000) / 3
                        )
                        addedHere += 1
                        if addedHere >= 5 { break }
                    }
                    if addedHere > 0 && cands.count >= 22 { break }
                }
            }
        }

        // 3d. 简拼高频词组召回（2~4 位无锁定）
        if lockedPrefixPy.isEmpty && !hasManualSep && pureAllDigits.count >= 2 && pureAllDigits.count <= 4 {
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

        // 3e. 单字兜底（保证每个合法音节公平保底，绝不漏掉 c/s/z 等）
        if !lockedParts.isEmpty {
            let firstL = lockedParts[0]
            if let list = pinyinToSingles[firstL.syllable] {
                for (w, f) in list.prefix(32) {
                    addCand(
                        text: w,
                        py: firstL.syllable,
                        consumedRaw: firstL.rawLen,
                        consumedLocked: 1,
                        baseScore: (remPureDigits.isEmpty && lockedParts.count == 1 ? 900_000 : 320_000) + min(f, 2_000_000) / 3
                    )
                }
            }
        } else {
            if firstChunk.count == 1, let list = prefixToSyllables[firstChunk] {
                var singlePool: [(String, String, Int)] = []
                for (syl, _) in list.prefix(16) {
                    if let chars = pinyinToSingles[syl] {
                        for (w, f) in chars.prefix(4) {
                            singlePool.append((w, syl, f))
                        }
                    }
                }
                singlePool.sort { $0.2 > $1.2 }
                for (w, syl, f) in singlePool.prefix(40) {
                    addCand(
                        text: w,
                        py: syl,
                        consumedRaw: leadingSeps + 1,
                        consumedLocked: 0,
                        baseScore: 260_000 + min(f, 2_000_000) / 2
                    )
                }
            } else {
                // 首段所有合法等长音节公平召回（如 226 -> ban/bao/cao/can 各保底 4 个高频字）
                if let bestFirst = segmented.firstSyllableLen, bestFirst > 0 {
                    let firstSub = String(firstChunk.prefix(bestFirst))
                    let firstSyls = digitsToSyllables[firstSub] ?? []
                    for (sIdx, (syl, _)) in firstSyls.prefix(6).enumerated() {
                        let consumeLen = leadingSeps + syl.count
                        if let chars = pinyinToSingles[syl] {
                            for (cIdx, (w, f)) in chars.prefix(12).enumerated() {
                                let fairBonus = (cIdx < 4) ? (90_000 - sIdx * 8_000) : 0
                                addCand(
                                    text: w,
                                    py: syl,
                                    consumedRaw: consumeLen,
                                    consumedLocked: 0,
                                    baseScore: 260_000 + fairBonus + min(f, 2_000_000) / 4
                                )
                            }
                        }
                    }
                }
                // 尾段/未输完音节的前缀单字补充
                if firstChunk.count <= 4, let prefList = prefixToSyllables[firstChunk] {
                    for (syl, _) in prefList.prefix(8) {
                        if let chars = pinyinToSingles[syl] {
                            for (w, f) in chars.prefix(4) {
                                addCand(
                                    text: w,
                                    py: syl,
                                    consumedRaw: leadingSeps + firstChunk.count,
                                    consumedLocked: 0,
                                    baseScore: 140_000 + min(f, 2_000_000) / 5
                                )
                            }
                        }
                    }
                }
            }
        }

        cands.sort { $0.score > $1.score }
        if cands.count > 60 {
            cands = Array(cands.prefix(60))
        }

        // 4. 智能 preedit：优先与排第 1 的整串候选词拼音完全同步！
        let fallbackParts = lockedPrefixPy + segmented.syllables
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

    /// 轻量 Viterbi 整句拼词：支持已锁定音节 + 未锁定数字串的自由最优组合（例如九思/长句/生造词）
    private func viterbiCompose(lockedPy: [String], remRaw: String) -> [(text: String, pinyin: String, score: Int)] {
        var results: [(String, String, Int)] = []

        // 构造已锁定部分的前缀汉字+拼音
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

        // 若全部已锁定（无剩余数字），组合多种高频字排列（如锁定 wo + cao -> 我草/卧槽/我操/握草）
        let remPure = remRaw.filter { $0 >= "2" && $0 <= "9" }
        if remPure.isEmpty {
            if lockedPy.count == 2,
               let l0 = pinyinToSingles[lockedPy[0]],
               let l1 = pinyinToSingles[lockedPy[1]] {
                let fullPy = lockedPy.joined(separator: "'")
                for a in l0.prefix(3) {
                    for b in l1.prefix(4) {
                        let sc = (min(a.freq, 2_000_000) + min(b.freq, 2_000_000)) / 25
                        results.append((a.word + b.word, fullPy, sc))
                    }
                }
                results.sort { $0.2 > $1.2 }
                return Array(results.prefix(6))
            }
            if !lockedWord.isEmpty {
                return [(lockedWord, lockedPy.joined(separator: "'"), lockedScore)]
            }
            return []
        }

        // 对剩余部分按词组/单字做 DP 拼接（仅对长度 <= 18 做，保证微秒级耗时）
        let chunks = remRaw.split(separator: "'").map(String.init)
        var builtText = lockedWord
        var builtPy = lockedPy
        var totalSc = lockedScore

        for chunk in chunks {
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
                    if let list = exactMap[sub], let best = list.first {
                        let wordBonus = best.isSingle ? 15_000 : (step * 45_000)
                        let sc = dp[i].score + wordBonus + min(best.freq, 2_000_000) / 40 - 12_000
                        if sc > dp[i + step].score {
                            dp[i + step] = (sc, i, best.word, best.pinyin)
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

    private func segmentPinyin(_ remRaw: String) -> (syllables: [String], firstSyllableLen: Int?) {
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
                    if let list = digitsToSyllables[sub], let top = list.first {
                        matchedAny = true
                        let gain = step * 100_000 + min(top.weight / 200, 60_000) - 20_000
                        let candScore = dp[i].score + gain
                        if candScore > dp[i + step].score {
                            dp[i + step] = (candScore, i, top.syllable)
                        }
                    }
                }
                if !matchedAny || i + maxStep == n {
                    let remSub = String(chars[i..<n])
                    if remSub.count <= 5, let plist = prefixToSyllables[remSub], let top = plist.first {
                        let shown = String(top.syllable.prefix(remSub.count))
                        let candScore = dp[i].score + remSub.count * 20_000 - 40_000
                        if candScore > dp[n].score {
                            dp[n] = (candScore, i, shown)
                        }
                    }
                }
                let fallbackScore = dp[i].score - 100_000
                if fallbackScore > dp[i + 1].score {
                    let fallbackLetter = String(Self.lettersForDigit(chars[i]).first ?? chars[i])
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

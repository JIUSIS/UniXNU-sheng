// SPDX-License-Identifier: BSD-2-Clause-Patent
// 原生中文 T9 九宫格拼音引擎（全拼 + 简拼 + 左侧音节锁定 + 长句分段连续上屏 + 本地词频记忆）

import Foundation

public struct OPDT9Candidate: Equatable, Sendable {
    public let text: String
    public let pinyin: String
    /// 选中后从 rawDigits 中需要消耗掉的字符数（含已锁定音节对应的位数与隔音符）
    public let consumedRawCount: Int
    /// 选中后是否消耗掉全部已锁定音节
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
    // 键位映射：2-9 映射到对应字母集合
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

    // 标准普通话合法拼音音节表（约 410 个），词库加载后还会并入词库中的全部单字音节
    private var validSyllables: Set<String> = []
    /// T9 数字串 -> 该数字串对应的所有合法完整音节（按总字频降序）
    private var digitsToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    /// T9 数字串 -> 以该数字串为前缀的所有合法音节（用于正在输入到一半时的实时联想）
    private var prefixToSyllables: [String: [(syllable: String, weight: Int)]] = [:]
    /// 准确完整拼音音节 -> 单字列表（按字频降序）
    private var pinyinToSingles: [String: [(word: String, freq: Int)]] = [:]
    /// 完整 T9 数字串 -> 词组/单字列表（按词频降序）
    private var exactMap: [String: [OPDT9DictEntry]] = [:]
    /// 简拼 T9 数字串（2~4 位首字母）-> 高频词组（按词频降序，每桶限 Top 28）
    private var abbrMap: [String: [OPDT9DictEntry]] = [:]
    /// 本地用户自学习词频：key = "\(pinyin)|\(word)" -> 选中次数
    private var userFreq: [String: Int] = [:]

    public private(set) var isLoaded: Bool = false
    public private(set) var totalEntries: Int = 0

    // 当前组合状态
    /// 用户输入的数字串（只包含 '2'..'9' 和隔音符 "'"）
    public private(set) var rawInput: String = ""
    /// 用户通过左侧拼音栏锁定的前缀音节及其各自占用的 rawInput 字符数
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

    // MARK: - 词库加载（后台线程解析，主线程无卡顿切换）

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
        // 词库异步加载完成前的极速兜底（防止启动前 30ms 内点击无候选）
        let seed: [(String, String, Int)] = [
            ("ni", "你", 3000000), ("hao", "好", 2800000), ("wo", "我", 3500000),
            ("de", "的", 5000000), ("shi", "是", 4000000), ("le", "了", 3800000),
            ("bu", "不", 3600000), ("zai", "在", 2600000), ("men", "们", 2000000),
            ("ni'hao", "你好", 500000), ("wo'men", "我们", 450000), ("xie'xie", "谢谢", 400000),
        ]
        var exact: [String: [OPDT9DictEntry]] = [:]
        var singles: [String: [(String, Int)]] = [:]
        var sylWeight: [String: Int] = [:]
        for (py, w, f) in seed {
            let d = Self.pinyinToDigits(py)
            let isSingle = (w.count == 1)
            exact[d, default: []].append(OPDT9DictEntry(digits: d, pinyin: py, word: w, freq: f, isSingle: isSingle))
            if isSingle {
                singles[py, default: []].append((w, f))
                sylWeight[py, default: 0] += f
            }
        }
        applyBuiltIndex(exact: exact, abbr: [:], singles: singles, sylWeight: sylWeight, total: seed.count)
    }

    private func loadDictionaryAsync() {
        let dictURL = Bundle.main.url(forResource: "t9_dict", withExtension: "txt")
            ?? URL(fileURLWithPath: "/Applications/ShengTabletUI.app/Contents/Resources/t9_dict.txt")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let content = try? String(contentsOf: dictURL, encoding: .utf8) else {
                print("[sheng-t9] failed to load t9_dict.txt from \(dictURL.path)")
                fflush(stdout)
                return
            }

            var exact: [String: [OPDT9DictEntry]] = [:]
            exact.reserveCapacity(36000)
            var abbr: [String: [OPDT9DictEntry]] = [:]
            abbr.reserveCapacity(12000)
            var singles: [String: [(String, Int)]] = [:]
            singles.reserveCapacity(450)
            var sylWeight: [String: Int] = [:]
            sylWeight.reserveCapacity(450)
            var count = 0

            content.enumerateLines { line, _ in
                if line.isEmpty { return }
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard parts.count >= 4 else { return }
                let digits = String(parts[0])
                let py = String(parts[1])
                let word = String(parts[2])
                let freq = Int(parts[3]) ?? 1
                let isSingle = (word.count == 1)
                let entry = OPDT9DictEntry(digits: digits, pinyin: py, word: word, freq: freq, isSingle: isSingle)
                exact[digits, default: []].append(entry)
                count += 1

                if isSingle {
                    singles[py, default: []].append((word, freq))
                    sylWeight[py, default: 0] += freq
                } else {
                    // 建立 2~4 字高频词组的简拼索引（仅取高频词，保持内存紧凑、结果精准）
                    let syls = py.split(separator: "'")
                    if syls.count >= 2 && syls.count <= 4 && freq >= 800 {
                        var abbrDigits = ""
                        abbrDigits.reserveCapacity(syls.count)
                        var ok = true
                        for s in syls {
                            if let first = s.first, let d = Self.charToDigit[first] {
                                abbrDigits.append(d)
                            } else {
                                ok = false
                                break
                            }
                        }
                        if ok {
                            abbr[abbrDigits, default: []].append(entry)
                        }
                    }
                }
            }

            // 对每个桶按词频降序排列，简拼桶截断前 28 条最高频词
            for (k, arr) in exact {
                if arr.count > 1 {
                    exact[k] = arr.sorted { a, b in
                        if a.isSingle != b.isSingle && k.count >= 4 { return !a.isSingle }
                        return a.freq > b.freq
                    }
                }
            }
            for (k, arr) in abbr {
                let sorted = arr.sorted { $0.freq > $1.freq }
                abbr[k] = sorted.count > 28 ? Array(sorted.prefix(28)) : sorted
            }
            for (k, arr) in singles {
                if arr.count > 1 {
                    singles[k] = arr.sorted { $0.1 > $1.1 }
                }
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyBuiltIndex(exact: exact, abbr: abbr, singles: singles, sylWeight: sylWeight, total: count)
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
        sylWeight: [String: Int],
        total: Int
    ) {
        self.exactMap = exact
        self.abbrMap = abbr
        self.pinyinToSingles = singles
        self.validSyllables = Set(sylWeight.keys)
        self.totalEntries = total

        var d2s: [String: [(String, Int)]] = [:]
        var p2s: [String: [(String, Int)]] = [:]
        for (syl, w) in sylWeight {
            let d = Self.pinyinToDigits(syl)
            d2s[d, default: []].append((syl, w))
            // 建立所有非空前缀映射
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
        // 单次组合上限 28 位，防止误触刷爆
        guard rawInput.count < 28 else { return }
        rawInput.append(digit)
        recomputeAndNotify()
    }

    /// 1 键在输入状态下用作分词隔音符
    public func appendSeparator() {
        guard !rawInput.isEmpty, rawInput.last != "'" else { return }
        rawInput.append("'")
        recomputeAndNotify()
    }

    /// 删除键：如果当前有输入则返回 true（由 T9 消化），无输入返回 false（交由系统发退格键）
    @discardableResult
    public func backspace() -> Bool {
        guard !rawInput.isEmpty else { return false }
        let lockedTotal = lockedParts.reduce(0) { $0 + $1.rawLen }
        if rawInput.count <= lockedTotal, !lockedParts.isEmpty {
            // 先解除最后一个锁定音节
            lockedParts.removeLast()
        } else {
            rawInput.removeLast()
            // 清理末尾多余隔音符以及失效的锁定音节
            while let last = lockedParts.last, lockedParts.reduce(0, { $0 + $1.rawLen }) > rawInput.count {
                _ = last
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

    /// 用户点击左侧拼音栏中的音节：锁定该音节（若点击已锁定的音节则解除该音节及之后的锁定）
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

    /// 选中第 index 个候选词，返回应上屏的文本（长句若只消耗前缀，会自动保留剩余输入继续选词）
    public func selectCandidate(at index: Int) -> String? {
        guard index >= 0 && index < currentResult.candidates.count else { return nil }
        let cand = currentResult.candidates[index]
        // 记录本地词频记忆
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

    /// 点击 preedit 药丸原样上屏当前拼音/数字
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

    // MARK: - 核心查询：音节切分 + 多路候选融合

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
        // 拆出：已锁定音节 + 剩余未锁定片段（按 "'" 分隔）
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

        // 1. 计算左侧拼音音节栏选项
        var sylOptions: [OPDT9SyllableOption] = []
        // 若已有锁定音节，先显示最后一个锁定音节（带高亮，点击可解锁）
        if let lastLocked = lockedParts.last {
            sylOptions.append(OPDT9SyllableOption(
                syllable: lastLocked.syllable,
                digitCount: lastLocked.rawLen,
                isLocked: true,
                weight: Int.max
            ))
        }

        // 计算剩余串首段（首个 "'" 之前）所有可能的合法拼音音节
        let firstChunk = String(remRaw.prefix { $0 != "'" })
        if !firstChunk.isEmpty {
            var seenSyl = Set<String>()
            var collected: [OPDT9SyllableOption] = []
            // 优先从最长的合法完整音节（最多 6 位，如 zhuang）到 1 位
            let maxLen = min(6, firstChunk.count)
            for len in stride(from: maxLen, through: 1, by: -1) {
                let sub = String(firstChunk.prefix(len))
                if let list = digitsToSyllables[sub] {
                    for (syl, w) in list {
                        if seenSyl.insert(syl).inserted {
                            // 给更长的音节适度加权，防止单字母声母抢走完整音节位置
                            let boosted = w + len * 150000
                            collected.append(OPDT9SyllableOption(syllable: syl, digitCount: len, isLocked: false, weight: boosted))
                        }
                    }
                }
            }
            // 如果还没有完整音节命中（比如刚按了 "94" -> zhi / wi?），补上对应首字母（如 w/x/y/z）方便单字/简拼过滤
            if collected.isEmpty, let firstDigit = firstChunk.first {
                let letters = Self.lettersForDigit(firstDigit)
                for l in letters {
                    let s = String(l)
                    if seenSyl.insert(s).inserted {
                        collected.append(OPDT9SyllableOption(syllable: s, digitCount: 1, isLocked: false, weight: 10))
                    }
                }
            }
            collected.sort { $0.weight > $1.weight }
            sylOptions.append(contentsOf: collected.prefix(12))
        }

        // 2. DP 计算剩余串的最佳拼音切分，拼装 preedit
        let segmented = segmentPinyin(remRaw)
        let preeditParts = lockedPrefixPy + segmented.syllables
        let preedit = preeditParts.isEmpty ? rawInput : preeditParts.joined(separator: "'")

        // 3. 多路候选词召回与打分融合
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
            let boost = (userFreq["\(py)|\(text)"] ?? 0) * 800000
            cands.append(OPDT9Candidate(
                text: text,
                pinyin: py,
                consumedRawCount: consumedRaw,
                consumedLockedCount: consumedLocked,
                score: baseScore + boost
            ))
        }

        let hasManualSep = remRaw.contains("'")
        // 3a. 全长精确匹配（词组与单字）
        if !pureAllDigits.isEmpty, let exactList = exactMap[pureAllDigits] {
            for e in exactList {
                guard matchesLocked(e.pinyin) else { continue }
                // 若用户输入了手动隔音符，验证音节切分兼容
                if hasManualSep && !isSeparatorCompatible(entryPinyin: e.pinyin, raw: rawInput) { continue }
                let bonus = e.isSingle ? 400000 : 1200000
                addCand(
                    text: e.word,
                    py: e.pinyin,
                    consumedRaw: rawInput.count,
                    consumedLocked: lockedParts.count,
                    baseScore: bonus + min(e.freq, 2_000_000)
                )
            }
        }

        // 3b. 正在输入最后一个音节一半时的前缀词组补全（例如输入 6442 -> 联想出 "你好" 64426? 仅限长度 >= 3 且无精确多字词时小范围辅助）
        // 3c. 长串分段前缀词组匹配（实现像手机一样的连续长句选词！）
        if pureAllDigits.count >= 3 {
            // 计算 rawInput 每个前缀位置（跳过 "'"）对应的纯数字前缀
            let prefixes = rawPrefixesWithDigits(rawInput)
            // 从倒数第二个前缀往短查（最长前缀词优先）
            for idx in stride(from: prefixes.count - 2, through: 0, by: -1) {
                let (pDigits, pRawLen) = prefixes[idx]
                if pRawLen < lockedTotal { break }
                if pDigits.count < 2 { break }
                if let list = exactMap[pDigits] {
                    var addedHere = 0
                    for e in list {
                        guard !e.isSingle else { continue }
                        guard matchesLocked(e.pinyin) else { continue }
                        let lenBonus = pDigits.count * 45000
                        addCand(
                            text: e.word,
                            py: e.pinyin,
                            consumedRaw: pRawLen,
                            consumedLocked: lockedParts.count,
                            baseScore: 500000 + lenBonus + min(e.freq, 1_500_000) / 2
                        )
                        addedHere += 1
                        if addedHere >= 6 { break }
                    }
                    if addedHere > 0 && cands.count >= 18 { break }
                }
            }
        }

        // 3d. 简拼高频词组召回（当无锁定音节且总位数 2~4 时，如 64 -> 你好，94 -> 知道/中国）
        if lockedPrefixPy.isEmpty && !hasManualSep && pureAllDigits.count >= 2 && pureAllDigits.count <= 4 {
            if let abbrList = abbrMap[pureAllDigits] {
                for (i, e) in abbrList.prefix(12).enumerated() {
                    // 仅保留超高频简拼词，避免淹没常规全拼单字
                    let abbrScore = 480000 + min(e.freq, 1_500_000) / 3 - i * 8000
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

        // 3e. 已锁定单音节或首音节单字兜底（保证任何时候都能选单字逐步拼完）
        if !lockedParts.isEmpty && remPureDigits.isEmpty {
            // 全部数字都已锁定为音节：若锁定了 1 个音节，给出该音节全部单字
            if lockedParts.count == 1, let list = pinyinToSingles[lockedParts[0].syllable] {
                for (w, f) in list.prefix(40) {
                    addCand(
                        text: w,
                        py: lockedParts[0].syllable,
                        consumedRaw: lockedParts[0].rawLen,
                        consumedLocked: 1,
                        baseScore: 700000 + min(f, 2_000_000)
                    )
                }
            } else if lockedParts.count > 1 {
                // 锁定了多个音节但整词无命中：先出首锁定音节单字方便逐字上屏
                let firstL = lockedParts[0]
                if let list = pinyinToSingles[firstL.syllable] {
                    for (w, f) in list.prefix(25) {
                        addCand(
                            text: w,
                            py: firstL.syllable,
                            consumedRaw: firstL.rawLen,
                            consumedLocked: 1,
                            baseScore: 300000 + min(f, 2_000_000) / 2
                        )
                    }
                }
            }
        } else if lockedParts.isEmpty {
            // 未锁定时，为首音节提供丰富单字（比如按 64426 也能选单字 "你" 消耗前 2 位）
            let firstSyls: [(String, Int)]
            if let bestFirst = segmented.firstSyllableLen, bestFirst > 0 {
                let firstSub = String(firstChunk.prefix(bestFirst))
                firstSyls = digitsToSyllables[firstSub] ?? []
            } else {
                firstSyls = []
            }

            // 如果只有 1 位数字，召回以该数字对应声母开头的最高频单字
            if firstChunk.count == 1, let list = prefixToSyllables[firstChunk] {
                var singlePool: [(String, String, Int)] = []
                for (syl, _) in list.prefix(12) {
                    if let chars = pinyinToSingles[syl] {
                        for (w, f) in chars.prefix(4) {
                            singlePool.append((w, syl, f))
                        }
                    }
                }
                singlePool.sort { $0.2 > $1.2 }
                for (w, syl, f) in singlePool.prefix(36) {
                    addCand(
                        text: w,
                        py: syl,
                        consumedRaw: leadingSeps + 1,
                        consumedLocked: 0,
                        baseScore: 200000 + min(f, 2_000_000)
                    )
                }
            } else {
                // 召回首完整音节对应单字（包含其他等长同数字串音节）
                for (syl, _) in firstSyls.prefix(4) {
                    let consumeLen = leadingSeps + syl.count
                    if let chars = pinyinToSingles[syl] {
                        for (w, f) in chars.prefix(24) {
                            addCand(
                                text: w,
                                py: syl,
                                consumedRaw: consumeLen,
                                consumedLocked: 0,
                                baseScore: 220000 + min(f, 2_000_000) / 3
                            )
                        }
                    }
                }
                // 再兜底：若 firstChunk 是某个音节的未完前缀（如 "94" -> zhi/zh...，或 "74" -> shi/qi），把所有前缀音节单字也补一点进来
                if firstChunk.count <= 4, let prefList = prefixToSyllables[firstChunk] {
                    for (syl, _) in prefList.prefix(6) {
                        if let chars = pinyinToSingles[syl] {
                            for (w, f) in chars.prefix(6) {
                                addCand(
                                    text: w,
                                    py: syl,
                                    consumedRaw: leadingSeps + firstChunk.count,
                                    consumedLocked: 0,
                                    baseScore: 120000 + min(f, 2_000_000) / 4
                                )
                            }
                        }
                    }
                }
            }
        } else {
            // 有锁定音节 + 还有剩余数字，如果整词没召回够，允许先上屏第一个锁定音节的单字
            let firstL = lockedParts[0]
            if let list = pinyinToSingles[firstL.syllable] {
                for (w, f) in list.prefix(20) {
                    addCand(
                        text: w,
                        py: firstL.syllable,
                        consumedRaw: firstL.rawLen,
                        consumedLocked: 1,
                        baseScore: 180000 + min(f, 2_000_000) / 3
                    )
                }
            }
        }

        // 统一按综合得分降序，截断前 48 个（足够顶栏横滑 + 网格展开）
        cands.sort { $0.score > $1.score }
        if cands.count > 48 {
            cands = Array(cands.prefix(48))
        }

        return OPDT9QueryResult(
            preedit: preedit,
            candidates: cands,
            syllables: sylOptions,
            isComposing: true
        )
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
        // 确保 raw 里每一个 "'" 的位置恰好落在 entryPinyin 的音节边界上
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

            // DP：dp[i] = (score, prevIdx, chosenSyl)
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
                        // 偏好更少音节数（更完整音节）+ 高频音节
                        let gain = step * 100000 + min(top.weight / 100, 50000) - 20000
                        let candScore = dp[i].score + gain
                        if candScore > dp[i + step].score {
                            dp[i + step] = (candScore, i, top.syllable)
                        }
                    }
                }
                // 尾段允许合法前缀（正在输入一个音节的途中）
                if !matchedAny || i + maxStep == n {
                    let remSub = String(chars[i..<n])
                    if remSub.count <= 5, let plist = prefixToSyllables[remSub], let top = plist.first {
                        let shown = String(top.syllable.prefix(remSub.count))
                        let candScore = dp[i].score + remSub.count * 20000 - 40000
                        if candScore > dp[n].score {
                            dp[n] = (candScore, i, shown)
                        }
                    }
                }
                // 兜底单字符推进（防止 DP 断链）
                let fallbackScore = dp[i].score - 100000
                if fallbackScore > dp[i + 1].score {
                    let fallbackLetter = String(Self.lettersForDigit(chars[i]).first ?? chars[i])
                    dp[i + 1] = (fallbackScore, i, fallbackLetter)
                }
            }

            // 回溯路径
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

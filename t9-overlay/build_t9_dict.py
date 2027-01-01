#!/usr/bin/env python3
"""从开源 rime-ice (8105.dict.yaml + base.dict.yaml) 构建紧凑高效的中文 T9 九宫格词库。"""
import pathlib
import re
import sys
from collections import defaultdict

T9_MAP = {
    'a': '2', 'b': '2', 'c': '2',
    'd': '3', 'e': '3', 'f': '3',
    'g': '4', 'h': '4', 'i': '4',
    'j': '5', 'k': '5', 'l': '5',
    'm': '6', 'n': '6', 'o': '6',
    'p': '7', 'q': '7', 'r': '7', 's': '7',
    't': '8', 'u': '8', 'v': '8',
    'w': '9', 'x': '9', 'y': '9', 'z': '9',
}

CJK_RE = re.compile(r'^[\u4e00-\u9fff]+$')
PY_RE = re.compile(r'^[a-z]+$')


def py_to_t9(syllables):
    out = []
    for s in syllables:
        for ch in s:
            d = T9_MAP.get(ch)
            if not d:
                return None
            out.append(d)
    return ''.join(out)


def parse_rime_dict(path: pathlib.Path):
    entries = []
    in_body = False
    raw = path.read_bytes()
    if raw.startswith(b'\xff\xfe') or raw.startswith(b'\xfe\xff'):
        text = raw.decode('utf-16')
    else:
        text = raw.decode('utf-8-sig')
    for line in text.splitlines():
        line = line.rstrip('\r\n')
        if not in_body:
            if line.strip() == '...':
                in_body = True
            continue
        if not line or line.startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) < 2:
            continue
        word = parts[0].strip()
        py_raw = parts[1].strip().lower().replace('ü', 'v')
        freq = 1
        if len(parts) >= 3 and parts[2].strip().isdigit():
            freq = int(parts[2].strip())
        if not CJK_RE.match(word):
            continue
        syllables = [s for s in py_raw.split(' ') if s]
        if len(syllables) != len(word):
            continue
        if not all(PY_RE.match(s) for s in syllables):
            continue
        digits = py_to_t9(syllables)
        if not digits:
            continue
        entries.append((digits, "'".join(syllables), word, freq))
    return entries


def main():
    base_dir = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(r'E:\sheng-macos-dualboot\t9-build')
    out_path = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else base_dir / 't9_dict.txt'
    max_words = int(sys.argv[3]) if len(sys.argv) > 3 else 240000

    p8105 = base_dir / '8105.dict.yaml'
    pbase = base_dir / 'base.dict.yaml'

    singles = parse_rime_dict(p8105)
    phrases_raw = parse_rime_dict(pbase)

    # 合并去重：保留 (pinyin, word) 最高词频
    best_single = {}
    valid_syllables = set()
    for digits, py, word, freq in singles:
        valid_syllables.add(py)
        k = (digits, py, word)
        if k not in best_single or freq > best_single[k]:
            best_single[k] = freq

    best_phrase = {}
    for digits, py, word, freq in phrases_raw:
        if len(word) == 1:
            valid_syllables.add(py)
            k = (digits, py, word)
            if k not in best_single or freq > best_single[k]:
                best_single[k] = freq
            continue
        if len(word) > 5:
            continue
        k = (digits, py, word)
        if k not in best_phrase or freq > best_phrase[k]:
            best_phrase[k] = freq

    # 按词频降序选取 top max_words 条高频多字词组
    top_phrases = sorted(best_phrase.items(), key=lambda kv: (-kv[1], len(kv[0][2]), kv[0][2]))[:max_words]

    # 补充少量平板/macOS/黑苹果常用现代高频词（避免基础词库遗漏）
    extras = [
        ("hei'ping'guo", "黑苹果", 50000),
        ("xiao'mi", "小米", 120000),
        ("ping'ban", "平板", 100000),
        ("peng'pai", "澎湃", 60000),
        ("jiu'gong'ge", "九宫格", 60000),
        ("jiu'jian", "九键", 60000),
        ("ping'mu", "屏幕", 120000),
        ("jian'pan", "键盘", 120000),
        ("wei'xin", "微信", 180000),
        ("zhi'fu'bao", "支付宝", 120000),
        ("dou'yin", "抖音", 150000),
        ("bi'zhan", "B站", 0),  # skip non-cjk
        ("zhi'wen", "指纹", 80000),
        ("zhen'lv", "帧率", 80000),
        ("fu'chuang", "浮窗", 60000),
        ("xi'ping", "息屏", 60000),
        ("xiu'mian", "休眠", 80000),
        ("shu'ru'fa", "输入法", 90000),
        ("xuan'fu", "悬浮", 80000),
        ("shuang'xi'tong", "双系统", 80000),
        ("jiu'si", "九思", 60000),
        ("wo'cao", "卧槽", 80000),
        ("wo'cao", "我草", 45000),
        ("wo'cao", "我操", 35000),
    ]
    phrase_dict = {k: v for k, v in top_phrases}
    for py, word, freq in extras:
        if freq <= 0 or not CJK_RE.match(word):
            continue
        syls = py.split("'")
        d = py_to_t9(syls)
        if d:
            k = (d, py, word)
            if k not in phrase_dict or freq > phrase_dict[k]:
                phrase_dict[k] = freq

    all_rows = []
    for (digits, py, word), freq in best_single.items():
        all_rows.append((digits, py, word, freq))
    for (digits, py, word), freq in phrase_dict.items():
        all_rows.append((digits, py, word, freq))

    # 统一排序：先按 digits，再按词频降序
    all_rows.sort(key=lambda r: (r[0], -r[3], r[2]))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open('w', encoding='utf-8', newline='\n') as f:
        for digits, py, word, freq in all_rows:
            f.write(f'{digits}\t{py}\t{word}\t{freq}\n')

    size_kb = out_path.stat().st_size / 1024.0
    print(f'Built {out_path}: singles={len(best_single)}, phrases={len(phrase_dict)}, '
          f'total={len(all_rows)}, valid_syllables={len(valid_syllables)}, size={size_kb:.1f} KiB')

    # 顺手执行自测：验证关键 T9 词条存在性
    by_digits = defaultdict(list)
    for d, py, w, fr in all_rows:
        by_digits[d].append((py, w, fr))

    tests = [
        ("64426", "你好"),
        ("943943", "谢谢"),
        ("5468426", "今天"),
        ("842674", "天气"),
        ("94664486", "中国"),
        ("94664936", "中文"),
        ("743663", "什么"),
        ("93663226", "怎么办"),
        ("96226", "卧槽"),
        ("96226", "我草"),
        ("96226", "我操"),
        ("54874", "九思"),
        ("942664", "小米"),
        ("5426726", "键盘"),
        ("934946", "微信"),
        ("4347464486", "黑苹果"),
        ("548466443", "九宫格"),
    ]
    for code, expected in tests:
        top5 = [w for _, w, _ in by_digits.get(code, [])[:5]]
        ok = "OK" if expected in top5 else "MISS"
        print(f'  TEST {code:12s} expect={expected:4s} -> {ok} top5={top5}')


if __name__ == '__main__':
    main()

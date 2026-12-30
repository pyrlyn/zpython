"""Writes the tables of src/frontend/unicode.zig, from the Unicode data of CPython.

Run it with the pinned CPython when that one's Unicode version changes:
python3 src/frontend/unicode.py

unicode_tables.bin: six tables, one after another. Each is the number of its rows and then the rows, all of
32-bit little-endian integers:
  1. where a character starts or stops being allowed at the start of a name, from false at U+0000
  2. the same for the rest of a name
  3. character, offset and length of its full compatibility decomposition in table 4, sorted by the character
  4. the characters of these decompositions
  5. two characters and the one that they compose to, sorted
  6. character and its canonical combining class, where that is not 0, sorted
The tables 3 and 5 have only characters that names allow, without Hangul syllables, which follow a rule.

unicode_names.bin: compressed by zlib, one line for each name, "code;name" in hexadecimal without a prefix. The code
is missing where it is one more than the line before has. "first-last;prefix" stands for the names "prefix-code".
"""

import pathlib
import struct
import sys
import unicodedata
import zlib

# Names besides the ones that `unicodedata.name` returns. It cannot list them, but it looks them up.
ALIASES = """
NULL; NUL; START OF HEADING; SOH; START OF TEXT; STX; END OF TEXT; ETX; END OF TRANSMISSION; EOT; ENQUIRY; ENQ;
ACKNOWLEDGE; ACK; ALERT; BEL; BACKSPACE; BS; CHARACTER TABULATION; HORIZONTAL TABULATION; HT; TAB; LINE FEED; NEW
LINE; END OF LINE; EOL; LF; NL; LINE TABULATION; VERTICAL TABULATION; VT; FORM FEED; FF; CARRIAGE RETURN; CR; SHIFT
OUT; LOCKING-SHIFT ONE; SO; SHIFT IN; LOCKING-SHIFT ZERO; SI; DATA LINK ESCAPE; DLE; DEVICE CONTROL ONE; DC1; DEVICE
CONTROL TWO; DC2; DEVICE CONTROL THREE; DC3; DEVICE CONTROL FOUR; DC4; NEGATIVE ACKNOWLEDGE; NAK; SYNCHRONOUS IDLE;
SYN; END OF TRANSMISSION BLOCK; ETB; CANCEL; CAN; END OF MEDIUM; EOM; EM; SUBSTITUTE; SUB; ESCAPE; ESC; INFORMATION
SEPARATOR FOUR; FILE SEPARATOR; FS; INFORMATION SEPARATOR THREE; GROUP SEPARATOR; GS; INFORMATION SEPARATOR TWO;
RECORD SEPARATOR; RS; INFORMATION SEPARATOR ONE; UNIT SEPARATOR; US; SP; DELETE; DEL; PADDING CHARACTER; PAD; HIGH
OCTET PRESET; HOP; BREAK PERMITTED HERE; BPH; NO BREAK HERE; NBH; INDEX; IND; NEXT LINE; NEL; START OF SELECTED AREA;
SSA; END OF SELECTED AREA; ESA; CHARACTER TABULATION SET; HORIZONTAL TABULATION SET; HTS; CHARACTER TABULATION WITH
JUSTIFICATION; HORIZONTAL TABULATION WITH JUSTIFICATION; HTJ; LINE TABULATION SET; VERTICAL TABULATION SET; VTS;
PARTIAL LINE FORWARD; PARTIAL LINE DOWN; PLD; PARTIAL LINE BACKWARD; PARTIAL LINE UP; PLU; REVERSE LINE FEED; REVERSE
INDEX; RI; SINGLE SHIFT TWO; SINGLE-SHIFT-2; SS2; SINGLE SHIFT THREE; SINGLE-SHIFT-3; SS3; DEVICE CONTROL STRING; DCS;
PRIVATE USE ONE; PRIVATE USE-1; PU1; PRIVATE USE TWO; PRIVATE USE-2; PU2; SET TRANSMIT STATE; STS; CANCEL CHARACTER;
CCH; MESSAGE WAITING; MW; START OF GUARDED AREA; START OF PROTECTED AREA; SPA; END OF GUARDED AREA; END OF PROTECTED
AREA; EPA; START OF STRING; SOS; SINGLE GRAPHIC CHARACTER INTRODUCER; SGC; SINGLE CHARACTER INTRODUCER; SCI; CONTROL
SEQUENCE INTRODUCER; CSI; STRING TERMINATOR; ST; OPERATING SYSTEM COMMAND; OSC; PRIVACY MESSAGE; PM; APPLICATION
PROGRAM COMMAND; APC; NBSP; SHY; LATIN CAPITAL LETTER GHA; LATIN SMALL LETTER GHA; CGJ; ARABIC SMALL HIGH LIGATURE
ALEF WITH YEH BARREE; ALM; SYRIAC SUBLINEAR COLON SKEWED LEFT; KANNADA LETTER LLLA; LAO LETTER FO FON; LAO LETTER FO
FAY; LAO LETTER RO; LAO LETTER LO; TIBETAN MARK BKA- SHOG GI MGO RGYAN; HANGUL JONGSEONG YESIEUNG-KIYEOK; HANGUL
JONGSEONG YESIEUNG-SSANGKIYEOK; HANGUL JONGSEONG SSANGYESIEUNG; HANGUL JONGSEONG YESIEUNG-KHIEUKH; FVS1; FVS2; FVS3;
MVS; FVS4; SUNDANESE LETTER ARCHAIC I; ZWSP; ZWNJ; ZWJ; LRM; RLM; LRE; RLE; PDF; LRO; RLO; NNBSP; MMSP; WJ; LRI; RLI;
FSI; PDI; WEIERSTRASS ELLIPTIC FUNCTION; MICR ON US SYMBOL; MICR DASH SYMBOL; LEFTWARDS TRIANGLE-HEADED ARROW WITH
DOUBLE VERTICAL STROKE; RIGHTWARDS TRIANGLE-HEADED ARROW WITH DOUBLE VERTICAL STROKE; YI SYLLABLE ITERATION MARK;
MYANMAR LETTER KHAMTI LLA; PRESENTATION FORM FOR VERTICAL RIGHT WHITE LENTICULAR BRACKET; BYTE ORDER MARK; BOM;
ZWNBSP; CUNEIFORM SIGN NU11 TENU; CUNEIFORM SIGN NU11 OVER NU11 BUR OVER BUR; CUNEIFORM SIGN KALAM; BAMUM LETTER
PHASE-A MAEMGBIEE; BAMUM LETTER PHASE-B PUNGGAAM; BAMUM LETTER PHASE-B NGGOM; BAMUM LETTER PHASE-C SHETFON; BAMUM
LETTER PHASE-E NGGOP; MEDEFAIDRIN CAPITAL LETTER H; MEDEFAIDRIN CAPITAL LETTER NG; MEDEFAIDRIN SMALL LETTER H;
MEDEFAIDRIN SMALL LETTER NG; HENTAIGANA LETTER E-1; BYZANTINE MUSICAL SYMBOL FTHORA SKLIRON CHROMA VASIS; MENDE
KIKAKUI SYLLABLE M172 MBO; MENDE KIKAKUI SYLLABLE M174 MBOO
"""

HERE = pathlib.Path(__file__).resolve().parent
CHARACTERS = [chr(c) for c in range(sys.maxunicode + 1) if not 0xD800 <= c <= 0xDFFF]


def in_name(text):
    return ("a" + text).isidentifier()


def is_syllable(c):
    return 0xAC00 <= ord(c) <= 0xD7A3


def changes(allowed):
    result = []
    before = False
    for c in map(chr, range(sys.maxunicode + 1)):
        if allowed(c) != before:
            before = not before
            result.append((ord(c),))
    return result


def compositions():
    for c in CHARACTERS:
        parts = unicodedata.decomposition(c).split()
        if len(parts) == 2 and not parts[0].startswith("<"):
            pair = "".join(chr(int(part, 16)) for part in parts)
            # Some characters are excluded from composition.
            if in_name(c) and unicodedata.normalize("NFC", pair) == c:
                yield (ord(pair[0]), ord(pair[1]), ord(c))


def write_tables():
    decompositions = []
    text = []
    for c in CHARACTERS:
        full = unicodedata.normalize("NFKD", c)
        if full != c and in_name(c) and not is_syllable(c):
            decompositions.append((ord(c), len(text), len(full)))
            text += ((ord(part),) for part in full)
    classes = [(ord(c), unicodedata.combining(c)) for c in CHARACTERS if unicodedata.combining(c)]
    with open(HERE / "unicode_tables.bin", "wb") as file:
        for table in (changes(str.isidentifier), changes(in_name), decompositions, text, sorted(compositions()), classes):
            file.write(struct.pack("<I", len(table)))
            for row in table:
                file.write(struct.pack("<%dI" % len(row), *row))


def write_names():
    lines = []
    ranges = {}
    after = None
    for c in range(sys.maxunicode + 1):
        name = unicodedata.name(chr(c), None)
        if name is None:
            continue
        prefix, _, code = name.rpartition("-")
        if code == "%04X" % c:
            rows = ranges.setdefault(prefix, [])
            if rows and rows[-1][1] == c - 1:
                rows[-1][1] = c
            else:
                rows.append([c, c])
            continue
        lines.append(name if c == after else "%X;%s" % (c, name))
        after = c + 1
    for prefix, rows in ranges.items():
        lines += ("%X-%X;%s" % (first, last, prefix) for first, last in rows)
    aliases = [" ".join(alias.split()) for alias in ALIASES.split(";")] + ["VS%d" % i for i in range(1, 257)]
    for alias in aliases:
        lines.append("%X;%s" % (ord(unicodedata.lookup(alias)), alias))
    data = "".join(line + "\n" for line in lines).encode("ascii")
    (HERE / "unicode_names.bin").write_bytes(zlib.compress(data, 9))


write_tables()
write_names()

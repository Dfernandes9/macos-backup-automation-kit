#!/usr/bin/env python3
"""
wa_carve.py - recuperação forense de registros apagados do WhatsApp iOS (ChatStorage.sqlite).

Fontes varridas (sem depender do motor SQLite para o conteúdo morto):
  1. Páginas da freelist (trunk + leaf)       -> páginas inteiras liberadas, conteúdo antigo intacto
  2. Espaço não alocado de cada página b-tree -> entre o array de ponteiros e a área de células
  3. Freeblocks                               -> células apagadas dentro de páginas vivas
  4. Frames do arquivo -wal                   -> versões anteriores de páginas (maior rendimento)

Cada registro candidato é validado contra o esquema real (PRAGMA table_info) das tabelas
Core Data: contagem de colunas, Z_PK = NULL (alias de rowid), afinidade declarada por coluna
e faixa plausível de datas Cocoa. Depois é comparado com o banco vivo por rowid e ZSTANZAID.

Uso:
  python3 wa_carve.py carve    ChatStorage.sqlite [-w ChatStorage.sqlite-wal] -o saida/ [--utc-offset -3]
  python3 wa_carve.py receipts ChatStorage.sqlite [-w ChatStorage.sqlite-wal] -o saida/

Somente biblioteca padrão (Python >= 3.8). Os arquivos de origem nunca são abertos em escrita.
"""
import argparse, csv, hashlib, json, os, re, shutil, sqlite3, struct, sys
from datetime import datetime, timedelta, timezone

COCOA = 978307200
DATE_MIN, DATE_MAX = 2.4e8, 9.5e8          # ~2008 .. ~2031 em segundos Cocoa
TARGETS = ["ZWAMESSAGE", "ZWAMEDIAITEM", "ZWACHATSESSION", "ZWAGROUPMEMBER",
           "ZWAMESSAGEDATAITEM", "ZWAPROFILEPUSHNAME"]
OUT_COLS = ["ZCHATSESSION", "ZISFROMME", "ZMESSAGETYPE", "ZMESSAGESTATUS", "ZFROMJID", "ZTOJID",
            "ZTEXT", "ZSTANZAID", "ZMEDIAITEM", "ZMEDIALOCALPATH", "ZTITLE", "ZPARTNERNAME",
            "ZCONTACTJID", "ZMEMBERJID", "ZCONTACTNAME", "ZPUSHNAME", "ZJID"]


# ---------------------------------------------------------------- primitivas SQLite
def u16(b, i): return (b[i] << 8) | b[i + 1]
def u32(b, i): return struct.unpack_from(">I", b, i)[0]


def varint(b, i, end):
    v = 0
    for k in range(9):
        if i >= end:
            return None, i
        c = b[i]; i += 1
        if k == 8:
            return (v << 8) | c, i
        v = (v << 7) | (c & 0x7F)
        if c < 0x80:
            return v, i
    return v, i


def st_len(t):
    if t in (0, 8, 9): return 0
    if 1 <= t <= 4:    return t
    if t == 5:         return 6
    if t in (6, 7):    return 8
    if t in (10, 11):  return None
    return (t - 12) // 2 if t % 2 == 0 else (t - 13) // 2


def st_val(t, b, i, n):
    if t == 0: return None
    if t == 8: return 0
    if t == 9: return 1
    if 1 <= t <= 6: return int.from_bytes(b[i:i + n], "big", signed=True)
    if t == 7: return struct.unpack_from(">d", b, i)[0]
    raw = bytes(b[i:i + n])
    return raw.decode("utf-8", "replace") if t % 2 else raw


# ---------------------------------------------------------------- template de tabela
class Tpl:
    def __init__(self, name, info):
        self.name = name
        self.cols = [r[1] for r in info]
        self.decl = [(r[2] or "").upper() for r in info]
        self.idx = {c: i for i, c in enumerate(self.cols)}
        self.pk_alias = [i for i, r in enumerate(info) if r[5] and "INT" in (r[2] or "").upper()]
        self.min_cols = max(3, len(self.cols) - 15)   # ALTER TABLE: registros antigos têm menos colunas
        self.date_idx = [i for i, c in enumerate(self.cols) if "DATE" in c or "TIMESTAMP" in self.decl[i]]
        self.text_idx = [i for i, d in enumerate(self.decl) if "CHAR" in d or "TEXT" in d]

    def ok_types(self, types):
        n = len(types)
        if n < self.min_cols or n > len(self.cols):
            return False
        for i, t in enumerate(types):
            d = self.decl[i]
            if i in self.pk_alias:
                if t != 0: return False
            elif "INT" in d:
                if not (t <= 6 or t in (8, 9)): return False
            elif "CHAR" in d or "TEXT" in d:
                if not (t == 0 or (t >= 13 and t % 2)): return False
            elif "FLOAT" in d or "REAL" in d or "TIMESTAMP" in d or "DOUBLE" in d:
                if not (t <= 9): return False
        return True

    def ok_vals(self, vals):
        has_date = False
        for i in self.date_idx:
            if i < len(vals) and vals[i] is not None:
                v = vals[i]
                if not isinstance(v, (int, float)) or not (DATE_MIN <= v <= DATE_MAX):
                    return False
                has_date = True
        has_text = any(i < len(vals) and isinstance(vals[i], str) and vals[i].strip() for i in self.text_idx)
        return has_date or has_text

    def get(self, vals, col):
        i = self.idx.get(col)
        return vals[i] if i is not None and i < len(vals) else None


def parse_record(b, off, end, tpl):
    hl, p = varint(b, off, end)
    if hl is None or hl < 2 or hl > 10 * len(tpl.cols) or off + hl > end:
        return None
    hend = off + hl
    types = []
    while p < hend:
        t, p = varint(b, p, hend)
        if t is None or t in (10, 11):
            return None
        types.append(t)
        if len(types) > len(tpl.cols):
            return None
    if p != hend or not tpl.ok_types(types):
        return None
    vals, q, trunc = [], hend, False
    for t in types:
        n = st_len(t)
        if q + n > end:                      # transbordou a região (overflow page / sobrescrita)
            trunc = True
            vals.append(bytes(b[q:end]).decode("utf-8", "replace") + "[...]" if (t >= 13 and t % 2 and q < end) else None)
            q = max(q, end)
            continue
        vals.append(st_val(t, b, q, n)); q += n
    if trunc and sum(v is not None for v in vals) < 3:
        return None
    if not tpl.ok_vals(vals):
        return None
    return vals, q - off, trunc


# ---------------------------------------------------------------- leitura de páginas
class Image:
    """Arquivo principal + WAL (somente leitura, em memória)."""
    def __init__(self, db_path, wal_path=None):
        with open(db_path, "rb") as f:
            self.db = f.read()
        if self.db[:16] != b"SQLite format 3\x00":
            sys.exit("[!] cabeçalho SQLite inválido (arquivo cifrado ou corrompido?)")
        ps = u16(self.db, 16)
        self.ps = 65536 if ps == 1 else ps
        self.usable = self.ps - self.db[20]
        self.npages = len(self.db) // self.ps
        self.freelist_trunk = u32(self.db, 32)
        self.freelist_count = u32(self.db, 36)
        self.wal_frames = []                  # (frame_no, pgno, page_bytes)
        self.wal_latest = {}
        if wal_path and os.path.exists(wal_path):
            with open(wal_path, "rb") as f:
                w = f.read()
            if len(w) >= 32 and u32(w, 0) in (0x377F0682, 0x377F0683):
                wps = u32(w, 8)
                off, fno = 32, 0
                while off + 24 + wps <= len(w):
                    pgno = u32(w, off)
                    page = w[off + 24: off + 24 + wps]
                    fno += 1
                    self.wal_frames.append((fno, pgno, page))
                    self.wal_latest[pgno] = page
                    off += 24 + wps

    def page(self, n, prefer_wal=True):
        if prefer_wal and n in self.wal_latest:
            return self.wal_latest[n]
        if 1 <= n <= self.npages:
            return self.db[(n - 1) * self.ps: n * self.ps]
        return None

    def freelist_pages(self):
        trunks, leaves, seen, t = [], [], set(), self.freelist_trunk
        while t and t not in seen and t <= self.npages:
            seen.add(t)
            pg = self.page(t, prefer_wal=False)
            trunks.append(t)
            nleaf = u32(pg, 4)
            for k in range(min(nleaf, (self.usable - 8) // 4)):
                leaves.append(u32(pg, 8 + 4 * k))
            t = u32(pg, 0)
        return trunks, leaves


def btree_layout(buf, pgno, usable):
    base = 100 if pgno == 1 else 0
    t = buf[base]
    if t not in (2, 5, 10, 13):
        return None
    hsz = 8 if t in (10, 13) else 12
    nc = u16(buf, base + 3)
    cstart = u16(buf, base + 5) or 65536
    ptr0 = base + hsz
    ptr_end = ptr0 + 2 * nc
    if ptr_end > usable:
        return None
    regions = []
    if ptr_end < cstart <= usable:
        regions.append((ptr_end, cstart, "unalloc"))
    fb, seen = u16(buf, base + 1), set()
    while fb and fb not in seen and fb + 4 <= usable:
        seen.add(fb)
        nxt, sz = u16(buf, fb), u16(buf, fb + 2)
        if sz < 4 or fb + sz > usable:
            break
        regions.append((fb, fb + sz, "freeblock"))
        fb = nxt
    cells = [u16(buf, ptr0 + 2 * k) for k in range(nc)]
    return t, regions, cells


def leaf_table_cell(img, buf, off):
    U = img.usable
    P, p = varint(buf, off, U)
    rowid, p = varint(buf, p, U)
    if P is None or rowid is None:
        return None, None
    X = U - 35
    if P <= X:
        return rowid, bytes(buf[p:p + P])
    M = ((U - 12) * 32 // 255) - 23
    K = M + ((P - M) % (U - 4))
    local = K if K <= X else M
    payload = bytearray(buf[p:p + local])
    ovf, guard = (u32(buf, p + local) if p + local + 4 <= U else 0), 0
    while ovf and len(payload) < P and guard < 10000:
        pg = img.page(ovf)
        if pg is None:
            break
        payload += pg[4:U]
        ovf = u32(pg, 0); guard += 1
    return rowid, bytes(payload[:P])


# ---------------------------------------------------------------- carving
CAND = re.compile(rb"(?=(?:[\x02-\x7f]|[\x81-\x8f][\x00-\x7f])\x00[\x01-\x09])", re.S)
STR_RE = re.compile(rb"(?:[\x20-\x7e]|[\xc2-\xf4][\x80-\xbf]{1,3}|\n){6,}")
JID_RE = re.compile(rb"\d{6,20}(?:-\d{6,12})?@(?:s\.whatsapp\.net|g\.us|lid|broadcast)")


def carve_region(buf, start, end, tpls, hit):
    view = buf[start:end]
    nxt_ok = 0
    for m in CAND.finditer(view):
        o = m.start()
        if o < nxt_ok:
            continue
        for tpl in tpls:
            r = parse_record(buf, start + o, end, tpl)
            if r:
                vals, used, trunc = r
                hit(tpl, None, vals, start + o, trunc)
                nxt_ok = o + used
                break


def strings_region(buf, start, end, src, pgno, sink):
    chunk = bytes(buf[start:end])
    for m in STR_RE.finditer(chunk):
        s = m.group().decode("utf-8", "ignore").strip()
        if len(s) >= 6 and sum(ch.isalpha() for ch in s) >= 4:
            sink.append((src, pgno, start + m.start(), "texto", s))
    for m in JID_RE.finditer(chunk):
        sink.append((src, pgno, start + m.start(), "jid", m.group().decode()))


def fmt_date(v, tz):
    if not isinstance(v, (int, float)) or not (DATE_MIN <= v <= DATE_MAX):
        return ""
    return (datetime.fromtimestamp(v + COCOA, tz=timezone.utc) + timedelta(hours=tz)).strftime("%Y-%m-%d %H:%M:%S")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for blk in iter(lambda: f.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def stage(args):
    src_db = os.path.abspath(args.db)
    src_wal = os.path.abspath(args.wal) if args.wal else src_db + "-wal"
    src_shm = src_db + "-shm"
    work = os.path.join(args.out, "_work")
    os.makedirs(os.path.join(work, "main_only"), exist_ok=True)
    os.makedirs(os.path.join(work, "live"), exist_ok=True)
    custody = []
    for p in (src_db, src_wal, src_shm):
        if os.path.exists(p):
            custody.append((p, os.path.getsize(p), sha256(p)))
    main_only = os.path.join(work, "main_only", "ChatStorage.sqlite")
    live = os.path.join(work, "live", "ChatStorage.sqlite")
    shutil.copyfile(src_db, main_only)
    shutil.copyfile(src_db, live)
    has_wal = os.path.exists(src_wal)
    if has_wal:
        shutil.copyfile(src_wal, live + "-wal")
        if os.path.exists(src_shm):
            shutil.copyfile(src_shm, live + "-shm")
    return src_db, (src_wal if has_wal else None), main_only, live, custody


def load_templates(path):
    con = sqlite3.connect(f"file:{path}?immutable=1", uri=True)
    names = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    tpls = [Tpl(t, con.execute(f"PRAGMA table_info({t})").fetchall()) for t in TARGETS if t in names]
    con.close()
    tpls.sort(key=lambda t: -len(t.cols))     # mais colunas primeiro = validação mais restritiva
    return tpls


def load_live(path, tpls):
    con = sqlite3.connect(path)               # cópia: o checkpoint do WAL acontece só aqui
    live = {}
    for t in tpls:
        cols = [c for c in ("ZTEXT", "ZSTANZAID") if c in t.idx]
        sel = ", ".join(["Z_PK"] + cols)
        rows = con.execute(f"SELECT {sel} FROM {t.name}").fetchall()
        by_pk = {r[0]: r[1:] for r in rows}
        by_stanza = {}
        if "ZSTANZAID" in cols:
            k = cols.index("ZSTANZAID")
            by_stanza = {r[1 + k]: r for r in rows if r[1 + k]}
        live[t.name] = (by_pk, by_stanza, cols)
    con.close()
    return live


def cmd_carve(args):
    os.makedirs(args.out, exist_ok=True)
    src_db, src_wal, main_only, live_path, custody = stage(args)
    img = Image(main_only, src_wal)
    tpls = load_templates(main_only)
    if not tpls:
        sys.exit("[!] nenhuma tabela-alvo encontrada no esquema")
    live = load_live(live_path, tpls)

    rows, seen, strings = [], set(), []
    stats = {}

    def same(cur, text, trunc):
        if cur == text:
            return True
        if trunc and isinstance(cur, str) and isinstance(text, str):
            return cur.startswith(text.replace("[...]", "").rstrip("\ufffd"))
        return False

    def classify(tpl, rowid, vals, trunc):
        by_pk, by_stanza, cols = live[tpl.name]
        text = tpl.get(vals, "ZTEXT")
        stanza = tpl.get(vals, "ZSTANZAID")
        if rowid is not None and rowid in by_pk:
            cur = by_pk[rowid]
            cur_text = cur[cols.index("ZTEXT")] if "ZTEXT" in cols else None
            return "viva" if same(cur_text, text, trunc) else "VERSAO_ANTERIOR"
        if stanza and stanza in by_stanza:
            r = by_stanza[stanza]
            cur_text = r[1 + cols.index("ZTEXT")] if "ZTEXT" in cols else None
            return "viva" if same(cur_text, text, trunc) else "VERSAO_ANTERIOR"
        if rowid is not None or stanza:
            return "APAGADA"
        return "APAGADA_PROVAVEL"

    def make_hit(src, pgno):
        def hit(tpl, rowid, vals, off, trunc):
            status = classify(tpl, rowid, vals, trunc)
            if status == "viva" and not args.all:
                return
            key = (tpl.name, rowid, tpl.get(vals, "ZSTANZAID"), tpl.get(vals, "ZTEXT"),
                   tuple(tpl.get(vals, tpl.cols[i]) for i in tpl.date_idx[:1]))
            if key in seen:
                return
            seen.add(key)
            stats[(tpl.name, status)] = stats.get((tpl.name, status), 0) + 1
            d = {c: tpl.get(vals, c) for c in tpl.cols}
            first_date = next((tpl.get(vals, tpl.cols[i]) for i in tpl.date_idx
                               if tpl.get(vals, tpl.cols[i]) is not None), None)
            row = {"status": status, "tabela": tpl.name, "origem": src, "pagina": pgno, "offset": off,
                   "rowid": rowid if rowid is not None else "", "data_local": fmt_date(first_date, args.utc_offset),
                   "truncado": int(trunc)}
            for c in OUT_COLS:
                v = d.get(c)
                row[c] = "" if v is None else (v.hex() if isinstance(v, bytes) else v)
            row["registro_json"] = json.dumps(
                {k: (v.hex() if isinstance(v, bytes) else v) for k, v in d.items() if v is not None},
                ensure_ascii=False)
            rows.append(row)
        return hit

    def scan_page(buf, pgno, src, whole=False, structured=True):
        lay = btree_layout(buf, pgno, img.usable) if structured else None
        hit = make_hit(src, pgno)
        if lay:
            ptype, regions, cells = lay
            if ptype == 13 and (whole or src.startswith("wal")):
                for c in cells:                       # células íntegras de página morta / versão antiga
                    if c + 2 > img.usable:
                        continue
                    rowid, payload = leaf_table_cell(img, buf, c)
                    if payload is None:
                        continue
                    for tpl in tpls:
                        r = parse_record(payload, 0, len(payload), tpl)
                        if r:
                            hit(tpl, rowid, r[0], c, r[2]); break
            for a, b, kind in regions:
                carve_region(buf, a, b, tpls, make_hit(f"{src}:{kind}", pgno))
                strings_region(buf, a, b, f"{src}:{kind}", pgno, strings)
            if whole and ptype != 13:                 # página livre não-folha: varre tudo
                carve_region(buf, 0, img.usable, tpls, hit)
        elif whole:
            carve_region(buf, 0, img.usable, tpls, hit)
            strings_region(buf, 0, img.usable, src, pgno, strings)

    trunks, leaves = img.freelist_pages()
    free = set(trunks) | set(leaves)
    for p in trunks:
        buf = img.page(p, prefer_wal=False)
        nleaf = u32(buf, 4)
        a = 8 + 4 * nleaf
        carve_region(buf, a, img.usable, tpls, make_hit("main:freelist_trunk", p))
        strings_region(buf, a, img.usable, "main:freelist_trunk", p, strings)
    for p in leaves:
        if 1 <= p <= img.npages:
            scan_page(img.page(p, prefer_wal=False), p, "main:freelist_leaf", whole=True)
    for p in range(1, img.npages + 1):
        if p not in free:
            scan_page(img.page(p, prefer_wal=False), p, "main")
    for fno, pgno, page in img.wal_frames:
        scan_page(page, pgno, f"wal:frame{fno}")

    # -------- saída
    rec_csv = os.path.join(args.out, "recuperados.csv")
    fields = ["status", "tabela", "origem", "pagina", "offset", "rowid", "data_local", "truncado"] + OUT_COLS + ["registro_json"]
    rows.sort(key=lambda r: (r["tabela"], r["data_local"] or "9999", str(r["rowid"])))
    with open(rec_csv, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.DictWriter(f, fieldnames=fields); w.writeheader(); w.writerows(rows)
    str_csv = os.path.join(args.out, "strings_nao_alocadas.csv")
    with open(str_csv, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f); w.writerow(["origem", "pagina", "offset", "tipo", "valor"])
        dedup = set()
        for s in strings:
            if (s[3], s[4]) not in dedup:
                dedup.add((s[3], s[4])); w.writerow(s)

    rep = os.path.join(args.out, "relatorio.txt")
    with open(rep, "w", encoding="utf-8") as f:
        f.write(f"wa_carve - {datetime.now().isoformat(timespec='seconds')}\n\nCADEIA DE CUSTÓDIA (SHA-256 da origem, antes de qualquer leitura SQLite)\n")
        for p, sz, h in custody:
            f.write(f"  {h}  {sz:>12}  {p}\n")
        f.write(f"\nGEOMETRIA\n  page_size={img.ps} usable={img.usable} paginas={img.npages}\n"
                f"  freelist: cabecalho={img.freelist_count} trunks={len(trunks)} leaves={len(leaves)}\n"
                f"  WAL: {len(img.wal_frames)} frames, {len(img.wal_latest)} paginas distintas\n")
        f.write("\nTEMPLATES\n")
        for t in tpls:
            f.write(f"  {t.name}: {len(t.cols)} colunas\n")
        f.write("\nRESULTADO\n")
        for (t, s), n in sorted(stats.items()):
            f.write(f"  {t:<22} {s:<18} {n}\n")
        f.write(f"\n  strings em área não alocada: {len(dedup)}\n")
        if img.freelist_count == 0 and not img.wal_frames:
            f.write("\n  AVISO: freelist vazia e sem WAL -> provável VACUUM/auto_vacuum ou secure_delete.\n")
    print(open(rep, encoding="utf-8").read())
    print(f"[+] {rec_csv}\n[+] {str_csv}\n[+] {rep}")


# ---------------------------------------------------------------- recibos (protobuf genérico)
def pb_varint(b, i):
    v, s = 0, 0
    while i < len(b):
        c = b[i]; i += 1
        v |= (c & 0x7F) << s; s += 7
        if c < 0x80:
            return v, i
        if s > 63:
            break
    raise ValueError("varint")


def pb_walk(b, path, out, depth=0):
    i = 0
    while i < len(b):
        key, i = pb_varint(b, i)
        f, wt = key >> 3, key & 7
        if f == 0:
            raise ValueError("campo 0")
        p = f"{path}/{f}"
        if wt == 0:
            v, i = pb_varint(b, i); out.append((p, v))
        elif wt == 1:
            if i + 8 > len(b): raise ValueError("fixed64")
            out.append((p, struct.unpack_from("<d", b, i)[0])); i += 8
        elif wt == 5:
            if i + 4 > len(b): raise ValueError("fixed32")
            out.append((p, struct.unpack_from("<I", b, i)[0])); i += 4
        elif wt == 2:
            ln, i = pb_varint(b, i)
            if i + ln > len(b): raise ValueError("len")
            sub = b[i:i + ln]; i += ln
            sub_out = []
            try:
                if depth < 8 and ln:
                    pb_walk(sub, p, sub_out, depth + 1); out.extend(sub_out); continue
            except ValueError:
                pass
            try:
                out.append((p, sub.decode("utf-8")))
            except UnicodeDecodeError:
                out.append((p, "0x" + sub.hex()))
        else:
            raise ValueError("wiretype")


def ts_guess(v, tz):
    if isinstance(v, float) and DATE_MIN <= v <= DATE_MAX:
        return fmt_date(v, tz) + " (cocoa)"
    if isinstance(v, int):
        for div, tag in ((1, "unix"), (1000, "unix_ms")):
            x = v / div
            if 1.2e9 <= x <= 2.1e9:
                return (datetime.fromtimestamp(x, tz=timezone.utc) + timedelta(hours=tz)).strftime("%Y-%m-%d %H:%M:%S") + f" ({tag})"
        if DATE_MIN <= v <= DATE_MAX:
            return fmt_date(v, tz) + " (cocoa)"
    return ""


def cmd_receipts(args):
    os.makedirs(args.out, exist_ok=True)
    _, _, _, live_path, _ = stage(args)
    con = sqlite3.connect(live_path)
    cols = {r[1] for r in con.execute("PRAGMA table_info(ZWAMESSAGEINFO)")}
    if "ZRECEIPTINFO" not in cols:
        sys.exit("[!] ZWAMESSAGEINFO.ZRECEIPTINFO não existe nesta versão")
    q = """SELECT i.ZMESSAGE, m.ZSTANZAID, c.ZPARTNERNAME, m.ZMESSAGEDATE, substr(m.ZTEXT,1,80), i.ZRECEIPTINFO
           FROM ZWAMESSAGEINFO i LEFT JOIN ZWAMESSAGE m ON m.Z_PK = i.ZMESSAGE
           LEFT JOIN ZWACHATSESSION c ON c.Z_PK = m.ZCHATSESSION WHERE i.ZRECEIPTINFO IS NOT NULL"""
    path = os.path.join(args.out, "recibos.csv")
    n = 0
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(["msg_id", "stanza", "chat", "data_msg", "texto", "campo", "valor", "como_data"])
        for mid, stz, chat, md, txt, blob in con.execute(q):
            out = []
            try:
                pb_walk(bytes(blob), "", out)
            except ValueError:
                out = [("raw", "0x" + bytes(blob).hex())]
            for fld, v in out:
                w.writerow([mid, stz, chat, fmt_date(md, args.utc_offset), txt, fld, v, ts_guess(v, args.utc_offset)])
            n += 1
    print(f"[+] {n} blobs decodificados -> {path}")
    print("    Campos com JID + timestamp = destinatário + horário de entrega/leitura/reprodução.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("modo", choices=["carve", "receipts"])
    ap.add_argument("db", help="ChatStorage.sqlite (origem, nunca alterado)")
    ap.add_argument("-w", "--wal", help="arquivo -wal (padrão: <db>-wal)")
    ap.add_argument("-o", "--out", required=True, help="pasta de saída")
    ap.add_argument("--utc-offset", type=float, default=-3.0, help="fuso para datas (padrão -3, Brasília)")
    ap.add_argument("--all", action="store_true", help="inclui registros vivos encontrados (auditoria)")
    args = ap.parse_args()
    {"carve": cmd_carve, "receipts": cmd_receipts}[args.modo](args)


if __name__ == "__main__":
    main()

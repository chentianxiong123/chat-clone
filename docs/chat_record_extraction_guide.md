# 微信 & QQ 聊天记录提取完整指南

> 面向模型蒸馏/训练的数据提取技术文档
> 适用平台：Windows | 输出格式：JSONL

---

## 目录

- [概述](#概述)
- [微信 3.x 提取流程](#微信-3x-提取流程)
- [QQ PC 9.x 提取流程](#qq-pc-9x-提取流程)
- [QQ MsgContent 二进制格式详解](#qq-msgcontent-二进制格式详解)
- [JSONL 输出格式](#jsonl-输出格式)
- [已知问题与坑点](#已知问题与坑点)
- [工具链总结](#工具链总结)

---

## 概述

本项目从 Windows 端的微信 3.x（旧版）和 QQ 9.x（旧版 PC QQ）中提取聊天记录，输出为统一 JSONL 格式，供下游数据清洗、Session 切分、RAG 向量化和 SFT 训练使用。

两条流程的通用模式：

```
安装 QQ/微信 → 提取密钥 → 解密数据库 → 查询联系人表 → 导出 JSONL
```

| 平台 | 加密方式 | 密钥获取 | 数据库 |
|------|----------|----------|--------|
| 微信 3.x | SQLCipher 3 | 内存扫描 | `MicroMsg.db` + `MSG0.db`~`MSG7.db` |
| QQ 9.x | TEA 加密 | Frida hook | `Msg3.0.db` |

> ⚠️ 密钥在软件重启后会变化，需要重新提取。

---

## 微信 3.x 提取流程

### 前置条件

- WeChat 3.x 客户端运行中
- Python 3.10+ + `uv`
- 管理员权限（内存读取）

### Step 1 — 查找微信进程

```powershell
Get-Process -Name WeChat -ErrorAction SilentlyContinue | Format-Table Id, Path -AutoSize
```

### Step 2 — 提取数据库密钥

使用 `search_wechat_key` 工具从微信进程内存中扫描 64 位十六进制密钥：

```powershell
cd "<安装路径>\search_wechat_key\search_wechat_key-main"
uv run python search_wecaht_key.py
```

输出：64 字符十六进制密钥，例如 `xxxxxxx...`。

### Step 3 — 解密数据库

使用 `pywxdump` 的 `wxdump` 命令解密：

```powershell
cd "<安装路径>\wechat-decrypt\wechat-decrypt-main"
uv run wxdump decrypt -k <密钥> -i "<用户目录>\WeChat Files\<wxid>" -o "<输出目录>"
```

### Step 4 — 查找联系人

解密后的 `MicroMsg.db` 中，`Contact` 表包含联系人信息：

```python
import sqlite3
conn = sqlite3.connect(r"<解密目录>\de_MicroMsg.db")
cur = conn.cursor()
rows = cur.execute(
    "SELECT UserName, NickName, Remark, Alias FROM Contact "
    "WHERE NickName LIKE ? OR Remark LIKE ?",
    ('%关键词%', '%关键词%')
).fetchall()
```

### Step 5 — 导出消息为 JSONL

消息分布在 `Msg\Multi\MSG0.db` ~ `MSG7.db`，关键查询字段是 `StrTalker`（对方 wxid）：

```python
from pywxdump.wx_core.decryption import decrypt

KEY = "64-char-hex-key"
for i in range(8):
    src = f"<数据目录>\\Msg\\Multi\\MSG{i}.db"
    dst = f"<输出目录>\\de_MSG{i}.db"
    ok, _ = decrypt(KEY, src, dst)
```

对每个解密后的 `MSG*.db`：

```python
import sqlite3, json
from datetime import datetime

KEY = "密钥"
CONTACT_WXID = "目标wxid"

for i in range(8):
    conn = sqlite3.connect(f"file:<输出目录>\\de_MSG{i}.db?mode=ro", uri=True)
    cur = conn.cursor()
    cur.execute("SELECT localId, type, isSender, createTime, content, displayContent "
                "FROM MSG WHERE StrTalker=?", (CONTACT_WXID,))
    for local_id, msg_type, is_sender, create_time, content, display in cur.fetchall():
        if not content:
            continue
        dt = datetime.fromtimestamp(create_time).strftime('%Y-%m-%d %H:%M:%S')
        record = {
            "db": i,
            "localId": local_id,
            "type": msg_type,
            "isSender": is_sender,
            "createTime": create_time,
            "datetime": dt,
            "content": content,
            "displayContent": display,
        }
        print(json.dumps(record, ensure_ascii=False))
```

### SQLCipher 3 参数参考

| 参数 | 值 |
|------|-----|
| Page size | 4096 |
| KDF | PBKDF2-HMAC-SHA1, 64000 iterations |
| Reserve per page | 48 bytes (16 IV + 20 HMAC + 12 pad) |
| Salt | 16 bytes at file start |

---

## QQ PC 9.x 提取流程

### 前置条件

- QQ 9.x 旧版客户端（非 NT QQ）已安装并登录过
- Python 3.10+ + `uv`
- Frida 17.x（已在 wechat-decrypt venv 中安装）
- 管理员权限

### Step 1 — QQ 必须运行中

### Step 2 — 通过 Frida 提取 TEA 密钥

```powershell
cd "<安装路径>\qq-win-db-key"
& "<wechat-decrypt安装路径>\.venv\Scripts\python.exe" pcqq_get_key.py
```

输出：16 字节十六进制密钥，例如 `xx xx xx ...`（空格分隔）。

### Step 3 — 解密 Msg3.0.db

```powershell
& "<wechat-decrypt安装路径>\.venv\Scripts\python.exe" pcqq_dump.py ^
    --db "<数据目录>\Msg3.0.db" ^
    --key "<TEA密钥>"
```

输出：`Msg3.0.db_0_<时间戳>.db`（明文副本，约 1.4GB）。

> **重要**：TEA 密钥不是 SQLCipher 密钥，不能直接用 `sqlcipher3` 命令解密。QQ 内部的 `sqlite3_key` 函数会处理该密钥，只有 Frida hook 方式有效。

### Step 4 — 查找联系人的消息表

解密后的数据库中，每个好友/群聊对应一张表 `buddy_<UIN>`：

```python
import sqlite3

DB_PATH = r"<解密后的Msg3.0.db路径>"
MY_UIN = 自己的QQ号
FRIEND_UIN = 对方QQ号

conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
cur = conn.cursor()

# 列出所有 buddy 表
cur.execute("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'buddy_%'")
tables = [t[0] for t in cur.fetchall()]

# 查询目标联系人的消息数量
cnt = cur.execute(f"SELECT COUNT(*) FROM [buddy_{FRIEND_UIN}]").fetchone()[0]
```

### Step 5 — 导出消息（双层 TLV 解析）

**关键**：QQ MsgContent 是自定义二进制格式，不是 protobuf。文本嵌套在双层 TLV 中，单层解析会失败。

完整解析器见 [QQ MsgContent 二进制格式详解](#qq-msgcontent-二进制格式详解)。

导出框架：

```python
import sqlite3, json
from datetime import datetime

conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True)
cur = conn.cursor()
cur.execute(f"SELECT Time, SenderUin, MsgContent FROM [buddy_{FRIEND_UIN}]")

with open(f'qq_{FRIEND_UIN}_final.jsonl', 'w', encoding='utf-8') as f:
    for ts, sender, content in cur.fetchall():
        if not content:
            continue
        buf = bytes(content)
        text, msg_type = parse_msg_content(buf)   # 见下方格式详解
        if msg_type != "text" and not text:
            text = f"[{msg_type}]"
        record = {
            'time': datetime.fromtimestamp(ts).strftime('%Y-%m-%d %H:%M:%S'),
            'timestamp': ts,
            'sender': sender,
            'type': msg_type,
            'text': text,
        }
        f.write(json.dumps(record, ensure_ascii=False) + '\n')
```

---

## QQ MsgContent 二进制格式详解

QQ 9.x 的 `MsgContent` 字段是自定义二进制协议，结构如下：

### 头部

```
Header:  "MSG\0"  (4B) + reserved (4B)
Metadata: time (4B LE) + rand (4B LE) + color (4B LE)
Font:     fontsize (1B) + fontstyle (1B) + charset (1B) + fontfamily (1B)
          + fontname_len (2B LE) + fontname (N×2B UTF-16 LE) + skip (2B)
```

### TLV 条目

紧随头部之后是多个 TLV 条目，循环解析：

```
type (1B) + length (2B LE) + data (N bytes)
```

### 双层 TLV（文本消息）

文本消息的最外层 TLV `type=1`，其 `data` 中包含**内层 TLV**，内层 `type=1` 的 `data` 用 `UTF-16` 解码即为文本：

```
Outer TLV: type=1 → data = [ Inner TLV: type=1 → data = UTF-16 text ]
```

### TLV 类型表

| Type | 名称 | 说明 |
|------|------|------|
| 0 | 容器 | 包含子 TLV 条目 |
| 1 | 文本 | 内层 type=1 解码为 UTF-16 文本 |
| 2 | 表情 | QQ 内置表情 |
| 3 | 群图片 | 群聊图片标记 |
| 6 | 私聊图片/富文本 | 图片标记，**不包含文件路径** |
| 7 | 语音 | 语音消息 |
| 13 | 自定义表情 | QQ 自定义 emoji |
| 18 | 昵称 | 昵称元素 |
| 25 | 样式 | 字体/颜色元数据 |
| 26 | 视频 | 视频消息 |

### 正确解析代码

```python
import struct

def parse_msg_content(buf: bytes):
    """
    解析 QQ 9.x MsgContent 二进制格式
    返回: (text, msg_type)
    """
    if not buf or len(buf) < 30:
        return "", "unknown"

    off = 8  # 跳过 "MSG\0" + 4B padding
    try:
        off += 12  # time + rand + color
        off += 4   # fontsize + fontstyle + charset + fontfamily
        fn_len = struct.unpack_from('<H', buf, off)[0]
        off += 2
        if fn_len > 100 or fn_len % 2 != 0:
            return "", "unknown"
        off += fn_len + 2  # fontname (UTF-16) + skip
    except Exception:
        return "", "unknown"

    texts = []
    msg_type = "unknown"

    while off + 3 <= len(buf):
        try:
            t = buf[off]; off += 1
            l = struct.unpack_from('<H', buf, off)[0]; off += 2
            if l > len(buf) - off or l > 2000:
                break
            v = buf[off:off + l]
            off += l

            if t == 1:  # 文本（双层 TLV）
                msg_type = "text"
                inner_off = 0
                while inner_off + 3 <= len(v):
                    it = v[inner_off]; inner_off += 1
                    il = struct.unpack_from('<H', v, inner_off)[0]; inner_off += 2
                    if il > len(v) - inner_off or il > 500:
                        break
                    iv = v[inner_off:inner_off + il]
                    inner_off += il
                    if it == 1:
                        try:
                            text = iv.decode('utf-16')
                            if text.strip():
                                texts.append(text)
                        except UnicodeDecodeError:
                            pass
            elif t in (3, 6):
                msg_type = "image"
            elif t in (2, 13):
                msg_type = "emoji"
            elif t == 7:
                msg_type = "voice"
            elif t == 26:
                msg_type = "video"
        except Exception:
            break

    return " ".join(texts), msg_type
```

### 为什么单层解析会失败

之前用单层 TLV 直接搜索 `type=1` 找不到文本，因为文本被嵌套在**外层 type=1 的 data 内部**的另一层 `type=1` 中。必须做双层递归解析。

---

## JSONL 输出格式

### 微信输出

```json
{"db":0,"localId":12345,"type":1,"isSender":0,"createTime":1776543210,"datetime":"2026-05-03 14:30:00","content":"消息文本","displayContent":null}
```

| 字段 | 说明 |
|------|------|
| `db` | 来源分片编号 (0-7) |
| `localId` | 本地消息 ID |
| `type` | 消息类型（1=文本等） |
| `isSender` | 0=对方，1=自己 |
| `createTime` | Unix 时间戳 |
| `datetime` | 格式化时间 |
| `content` | 消息内容 |
| `displayContent` | 富文本显示内容 |

### QQ 输出

```json
{"time":"2022-10-04 12:00:00","timestamp":1664851200,"sender":123456789,"type":"text","text":"消息内容"}
```

| 字段 | 说明 |
|------|------|
| `time` | 格式化时间 |
| `timestamp` | Unix 时间戳 |
| `sender` | 发送方 UIN |
| `type` | text / image / emoji / voice / video |
| `text` | 文本内容，非文本消息用 `[type]` 标记 |

---

## 已知问题与坑点

### 微信

| 问题 | 说明 |
|------|------|
| pywxdump 解密 bug | `wxdump decrypt` 命令会在文件头前缀 `SQLite format 3\0` 导致损坏，应用 `pywxdump.wx_core.decryption.decrypt` 函数直接调用 |
| WeChat 4.x 不兼容 | 4.x 使用了不同的加密和存储方案，本流程不适用 |
| 密钥重启失效 | 每次微信重启后密钥变化，需重新运行 Step 2 |
| pywxdump 版本 | 最后可用版本为 v3.1.46 |

### QQ

| 问题 | 说明 |
|------|------|
| TEA 密钥 ≠ SQLCipher 密钥 | 直接用 `sqlcipher3` 尝试所有参数组合均失败，必须用 Frida hook 方式 |
| Msg3.0.db 可达 1.4GB+ | 用只读模式打开：`file:path?mode=ro` |
| 仅适用于旧版 QQ 9.x | NT QQ 使用不同存储格式，不兼容 |
| Frida 需要 QQ 进程运行 | 密钥提取和解密均要求 QQ 正在运行 |
| 图片路径不在 MsgContent 中 | type=6 只含图片标记，映射关系在 `Thumbnails.db` / `Msg3.0index.db` 中（需单独 Frida 解密） |
| 非文本消息约 1.6% | 图片、语音、视频消息无文本，用 `[type]` 占位 |

---

## 工具链总结

| 工具 | 路径（安装后） | 用途 |
|------|---------------|------|
| `search_wechat_key` | 本地 github 目录 | 微信密钥提取 |
| `pywxdump` | wechat-decrypt venv 内 | SQLCipher 3 数据库解密 |
| `pcqq_get_key.py` | qq-win-db-key | QQ TEA 密钥 Frida 提取 |
| `pcqq_dump.py` | qq-win-db-key | QQ Msg3.0.db Frida 解密 |
| `extract_qq_final.py` | 本项目 `scripts/` | QQ JSONL 导出脚本 |

---

## 输出数据规模参考

| 数据源 | 文件 | 大小 | 消息数 | 时间范围 |
|--------|------|------|--------|----------|
| 微信 | `*_clean.jsonl` | ~37MB | ~357K 条 | 2022-11 ~ 2026-07 |
| QQ | `*_final.jsonl` | ~37MB | ~379K 条 | 2022-10 ~ 2025-12 |
| **合计** | | **~74MB** | **~737K 条** | 近 4 年 |

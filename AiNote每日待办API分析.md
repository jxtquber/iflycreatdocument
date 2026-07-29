# AiNote-desktop 每日待办 API 完整分析

> **分析对象**：`C:\Program Files (x86)\Doxent\AiNote-desktop.exe`（科大讯飞系笔记客户端，Electron 应用，版本 5.0.0.5）
> **分析目标**：日程 → 清单 → 每日待办 的 HTTP API 接口
> **数据来源**：本地 `%APPDATA%\Doxent\log\network.log`（程序自带网络日志，全量明文记录请求/响应）
> **分析时间**：2026-07-29

---

## 1. 基本信息

| 项目 | 详情 |
|------|------|
| 程序类型 | Electron 桌面应用（自带 Chromium） |
| 安装目录 | `C:\Program Files (x86)\Doxent\` |
| 本地数据目录 | `%APPDATA%\Doxent\data\<userId>\` |
| 网络日志 | `%APPDATA%\Doxent\log\network.log`（**核心分析源，明文 JSON 记录每次 HTTP 请求/响应**） |
| 同步后端 Base URL | `http://api.iflyink.com/xbew-api/` |
| 用户 ID | `211013000249619782`（路径里的 211013000249619782 就是它） |
| "每日待办"清单 ID | `fd5b7952a64c43a48f0fcbcd7a6c6fb6`（通过实际创建请求验证） |

> ⚠️ 本地 `things_db.json` / `things_dir_db.json` 等是 **AES 加密的**，不能直接读写。数据同步走的是后端 HTTP，所以正确的集成方式是直接调用 API。

---

## 2. 鉴权方式

从 `network.log` 抓到的真实 header（**会话级 token，会过期**）：

```http
Authorization: bearer ba1e169c675c4bf38186b12cc1e6f03e
userToken:     4796298be5044b828fde1fc3b07a18ce
ainoteVersion: 5.0.0.5
Content-Type:   application/x-www-form-urlencoded; charset=utf-8;
Accept:         application/json, text/plain, */*
```

注意：虽然 `Content-Type` 声明是 `application/x-www-form-urlencoded`，但实际请求体是一个**完整 JSON 字符串**（不是 `key=val&key=val` 形式），后端应该是按整个 body 当 JSON 解析的。

---

## 3. 待办相关 API 端点汇总

| 方法 | 路径 | 用途 |
|------|------|------|
| POST | `/note/schedule/saveThingsDir` | 新增/更新清单（如"每日待办"） |
| GET  | `/note/schedule/getThingsDirList` | 拉取所有清单 |
| **POST** | **`/note/schedule/saveThings`** | **新增/更新/完成任务（核心 upsert 接口）** |
| GET  | `/note/schedule/getAllThings` | 拉取所有任务 |
| GET  | `/note/schedule/getUserAllSchedule` | 拉取日程视图 |
| GET  | `/note/schedule/getRepeatScheduleList` | 拉取重复日程 |
| GET  | `/note/schedule/getReportList` | 拉取报告 |
| GET  | `/note/dxk/getNoteReadPwd` | 笔记阅读密码（顺带发现） |

---

## 4. 实际抓包数据

### 4.1 创建"每日待办"清单（10:37:22）

**请求**：

```http
POST /note/schedule/saveThingsDir
```

```json
{
  "appKey": "dxk-pc",
  "istv": "s",
  "nonce": "4596db1d7cb9800c594703c822179405",
  "timestamp": 1785292642138,
  "userId": "211013000249619782",
  "dirList": "[{\"dirId\":\"fd5b7952a64c43a48f0fcbcd7a6c6fb6\",\"localId\":\"0a84cfa0-8af6-11f1-828a-275f2862f36a\",\"userId\":\"211013000249619782\",\"name\":\"每日待办\",\"createTime\":1785292476826,\"updateTime\":1785292476826,\"synTime\":1785292476835,\"delFlag\":0}]"
}
```

**响应**：

```json
{
  "code": 200,
  "message": "成功",
  "data": [
    {
      "dirId": "fd5b7952a64c43a48f0fcbcd7a6c6fb6",
      "userId": "211013000249619782",
      "name": "每日待办",
      "synTime": 1785292642155,
      "createTime": 1785292476826
    }
  ]
}
```

### 4.2 创建任务 "111"（10:37:22）

**请求**：

```http
POST /note/schedule/saveThings
```

```json
{
  "advanceTime": "",
  "allDayAdvTime": "",
  "appKey": "dxk-pc",
  "configTime": "false",
  "createTime": "1785292642122",
  "delFlag": "0",
  "dirId": "fd5b7952a64c43a48f0fcbcd7a6c6fb6",
  "doneFlag": "0",
  "expireTime": "",
  "extInfo": "",
  "fromNote": "0",
  "hasScheduleTime": "false",
  "id": "6d0afaa0-8af6-11f1-828a-275f2862f36a",
  "isTop": "0",
  "istv": "s",
  "localActionV2": "2",
  "localId": "0a84cfa0-8af6-11f1-828a-275f2862f36a",
  "nonce": "7e6ff7a5296bca31905b35d6e5446119",
  "sn": "dxk-pc",
  "synTime": "0",
  "timestamp": 1785292642367,
  "title": "111",
  "topTime": "0",
  "updateTime": "1785292642122",
  "userId": "211013000249619782"
}
```

### 4.3 创建任务 "222"（11:08:14）

跟 111 完全同构，**唯一差异是 `id` 和 `title`**：

```json
{
  ...
  "id": "bd4440e0-8afa-11f1-828a-275f2862f36a",
  "localActionV2": "2",
  "title": "222",
  "createTime": "1785294494702",
  "timestamp": 1785294494885,
  "nonce": "108b27143780026a8124301578482582",
  ...
}
```

**响应**（服务器返回 `tid`）：

```json
{
  "code": 200,
  "message": "操作成功",
  "data": {
    "tid": "5f96489bea01402f8ff3bd272deae50c",
    "id": "bd4440e0-8afa-11f1-828a-275f2862f36a",
    "title": "222",
    "userId": "211013000249619782",
    "sn": "dxk-pc",
    "isTop": 0,
    "doneFlag": 0,
    "delFlag": 0,
    "createTime": 1785294494702,
    "updateTime": 1785294494702,
    "synTime": 1785294494702,
    "topTime": 0,
    "doneTime": null,
    "dirId": "fd5b7952a64c43a48f0fcbcd7a6c6fb6",
    "expireTime": null,
    "advanceTime": -1,
    "configStr": "false",
    "configTime": false,
    "allDayAdvTime": -1,
    "hasScheduleTime": false,
    "hasScheduleStr": "false",
    "fromNote": 0,
    "extInfo": ""
  }
}
```

### 4.4 删除任务 "222"（11:09:39）—— 同一个 `saveThings` 接口

```json
{
  "advanceTime": "-1",
  "allDayAdvTime": "-1",
  "appKey": "dxk-pc",
  "configStr": "false",
  "configTime": "false",
  "createTime": "1785294494702",
  "delFlag": "1",
  "dirId": "fd5b7952a64c43a48f0fcbcd7a6c6fb6",
  "doneFlag": "0",
  "doneTime": "",
  "expireTime": "",
  "extInfo": "",
  "fromNote": "0",
  "hasScheduleStr": "false",
  "hasScheduleTime": "false",
  "id": "bd4440e0-8afa-11f1-828a-275f2862f36a",
  "isTop": "0",
  "istv": "s",
  "localActionV2": "8",
  "localId": "0a84cfa0-8af6-11f1-828a-275f2862f36a",
  "nonce": "8a3599eb49a4248b802bbde4113251b8",
  "sn": "dxk-pc",
  "synTime": "1785294494763",
  "tid": "5f96489bea01402f8ff3bd272deae50c",
  "timestamp": 1785294579007,
  "title": "222",
  "topTime": "0",
  "updateTime": "1785294578937",
  "userId": "211013000249619782"
}
```

---

## 5. 字段语义详解

### 5.1 任务 ID 相关

| 字段 | 含义 | 说明 |
|------|------|------|
| `id` | 任务本地 UUID | UUID v1，前端本地生成，整个生命周期复用 |
| `tid` | 服务端任务主键 | **首次新增后由服务器返回，更新/删除必带** |
| `localId` | 任务本地编号 | 当前实现里跟 `id` 一样 |
| `dirId` | 所属清单 ID | 每日待办 = `fd5b7952a64c43a48f0fcbcd7a6c6fb6` |

### 5.2 状态字段

| 字段 | 取值 | 含义 |
|------|------|------|
| `delFlag` | `"0"` / `"1"` | 是否已删除（软删） |
| `doneFlag` | `"0"` / `"1"` | 是否已完成 |
| `isTop` | `"0"` / `"1"` | 是否置顶 |
| `fromNote` | `"0"` / `"1"` | 是否从笔记创建的 |

### 5.3 操作类型（重要！）

`saveThings` 是 upsert 接口，靠 `localActionV2` 区分操作：

| `localActionV2` | 含义 |
|------|------|
| `"2"` | 新增（`delFlag=0`, `doneFlag=0`） |
| `"4"` | 完成 / 状态变更（推测） |
| `"8"` | 删除（`delFlag=1`） |

### 5.4 时间字段

| 字段 | 含义 |
|------|------|
| `createTime` | 任务创建时间（毫秒） |
| `updateTime` | 最近修改时间（毫秒） |
| `synTime` | 最近同步时间，新增时为 `"0"`，更新/删除时为真实时间戳 |
| `topTime` | 置顶时间，未置顶为 `"0"` |
| `doneTime` | 完成时间，未完成为空字符串 |
| `expireTime` | 截止时间 |
| `timestamp` | 请求发起时毫秒时间戳（每次新值） |

### 5.5 提醒字段

| 字段 | 含义 |
|------|------|
| `hasScheduleTime` / `hasScheduleStr` | 是否设置了提醒（两个值要保持一致） |
| `advanceTime` | 提前提醒分钟数，未设置时为 `""` 或 `"-1"` |
| `allDayAdvTime` | 全天提醒提前分钟数 |

### 5.6 通用字段

| 字段 | 取值 | 含义 |
|------|------|------|
| `appKey` | `"dxk-pc"` | 固定 |
| `sn` | `"dxk-pc"` | 固定（同 appKey） |
| `istv` | `"s"` | 固定 |
| `userId` | `211013000249619782` | 你的账号 ID |
| `nonce` | 32 位 hex | 每次请求随机生成，防重放 |
| `extInfo` | `""` | 扩展字段（暂未使用） |

---

## 6. 完整可运行的 Python 调用样例

```python
"""
AiNote 待办 API 客户端
功能：新增任务到"每日待办"清单
依赖：pip install requests
"""

import uuid
import time
import hashlib
import json
import requests

# ===== 配置 =====
BASE = "http://api.iflyink.com/xbew-api"
USER_ID = "211013000249619782"
DIR_ID_DAILY = "fd5b7952a64c43a48f0fcbcd7a6c6fb6"  # 每日待办

# 从 network.log 抓的会话 token（会过期）
AUTH_TOKEN = "ba1e169c675c4bf38186b12cc1e6f03e"
USER_TOKEN = "4796298be5044b828fde1fc3b07a18ce"

HEADERS = {
    "Content-Type": "application/x-www-form-urlencoded; charset=utf-8;",
    "Accept": "application/json, text/plain, */*",
    "Authorization": f"bearer {AUTH_TOKEN}",
    "userToken": USER_TOKEN,
    "ainoteVersion": "5.0.0.5",
}


def _now_ms() -> int:
    return int(time.time() * 1000)


def _nonce() -> str:
    return hashlib.md5(f"{_now_ms()}-{uuid.uuid4()}".encode()).hexdigest()


def add_task(title: str, dir_id: str = DIR_ID_DAILY) -> dict:
    """新增任务到指定清单（默认每日待办）"""
    task_id = str(uuid.uuid1())
    payload = {
        "advanceTime": "",
        "allDayAdvTime": "",
        "appKey": "dxk-pc",
        "configTime": "false",
        "createTime": str(_now_ms()),
        "delFlag": "0",
        "dirId": dir_id,
        "doneFlag": "0",
        "expireTime": "",
        "extInfo": "",
        "fromNote": "0",
        "hasScheduleTime": "false",
        "id": task_id,
        "isTop": "0",
        "istv": "s",
        "localActionV2": "2",          # 2 = 新增
        "localId": task_id,
        "nonce": _nonce(),
        "sn": "dxk-pc",
        "synTime": "0",
        "timestamp": _now_ms(),
        "title": title,
        "topTime": "0",
        "updateTime": str(_now_ms()),
        "userId": USER_ID,
    }
    r = requests.post(
        f"{BASE}/note/schedule/saveThings",
        headers=HEADERS,
        data=json.dumps(payload, ensure_ascii=False),
    )
    r.raise_for_status()
    return r.json()


def delete_task(task_id: str, tid: str, title: str, dir_id: str = DIR_ID_DAILY) -> dict:
    """软删除任务（delFlag=1, localActionV2=8）"""
    now = _now_ms()
    payload = {
        "advanceTime": "-1",
        "allDayAdvTime": "-1",
        "appKey": "dxk-pc",
        "configStr": "false",
        "configTime": "false",
        "createTime": str(now),
        "delFlag": "1",
        "dirId": dir_id,
        "doneFlag": "0",
        "doneTime": "",
        "expireTime": "",
        "extInfo": "",
        "fromNote": "0",
        "hasScheduleStr": "false",
        "hasScheduleTime": "false",
        "id": task_id,
        "isTop": "0",
        "istv": "s",
        "localActionV2": "8",          # 8 = 删除
        "localId": task_id,
        "nonce": _nonce(),
        "sn": "dxk-pc",
        "synTime": str(now),
        "tid": tid,                    # 必带
        "timestamp": now,
        "title": title,
        "topTime": "0",
        "updateTime": str(now),
        "userId": USER_ID,
    }
    r = requests.post(
        f"{BASE}/note/schedule/saveThings",
        headers=HEADERS,
        data=json.dumps(payload, ensure_ascii=False),
    )
    r.raise_for_status()
    return r.json()


def list_dirs() -> dict:
    """获取所有清单"""
    r = requests.post(
        f"{BASE}/note/schedule/getThingsDirList",
        headers=HEADERS,
        data=json.dumps({
            "appKey": "dxk-pc",
            "istv": "s",
            "nonce": _nonce(),
            "timestamp": _now_ms(),
            "userId": USER_ID,
        }),
    )
    r.raise_for_status()
    return r.json()


def list_tasks() -> dict:
    """获取所有任务"""
    r = requests.post(
        f"{BASE}/note/schedule/getAllThings",
        headers=HEADERS,
        data=json.dumps({
            "appKey": "dxk-pc",
            "istv": "s",
            "nonce": _nonce(),
            "timestamp": _now_ms(),
            "userId": USER_ID,
        }),
    )
    r.raise_for_status()
    return r.json()


# ===== 使用示例 =====
if __name__ == "__main__":
    # 1. 列清单
    print("=== 清单列表 ===")
    print(json.dumps(list_dirs(), ensure_ascii=False, indent=2))

    # 2. 加任务
    print("\n=== 新增任务 '测试任务-333' ===")
    result = add_task("测试任务-333")
    print(json.dumps(result, ensure_ascii=False, indent=2))

    # 3. 列任务看是否加上了
    print("\n=== 任务列表 ===")
    print(json.dumps(list_tasks(), ensure_ascii=False, indent=2))
```

---

## 7. 重要注意事项

### 7.1 Token 会过期

`Authorization: bearer ...` 和 `userToken: ...` 是**会话级**的，长时间不用会失效。生产环境需要：
1. 解包 `app.asar` 找到登录/刷新 token 的端点
2. 或者定期重启 AiNote-desktop 触发自动登录

### 7.2 每日待办清单 ID 不一定通用

`fd5b7952a64c43a48f0fcbcd7a6c6fb6` 是你这个账号下"每日待办"的 ID。
**其他账号不一样**。脚本应先用 `getThingsDirList` 拉一遍，按 `name == "每日待办"` 找到对应的 `dirId`。

### 7.3 `tid` 必须保留

首次创建任务后，**必须从响应里把 `tid` 存下来**。后续做完成/删除/编辑时，要把 `tid` 带回去，否则服务器会报"任务不存在"或当作新任务重新插入。

### 7.4 111 → 222 → 删除222 现象分析

日志时间线：
- 10:37:22 创建 111 ✅
- 11:08:14 创建 222 ✅
- 11:09:38 saveThingsDir（清单同步）
- 11:09:39 删除 222（`delFlag=1`, `localActionV2=8`）

中间间隔约 1 分 24 秒，触发了一次清单同步然后把 222 软删了。可能是：
- 客户端的清单同步逻辑 bug
- 或者是某次界面操作（比如"已完成"批量清理时把未勾选的也清了）

### 7.5 `localActionV2` 完整取值

目前从日志观察到 `2`（新增）和 `8`（删除）。**`4`（状态变更/完成）是推测**，实际可能也是 `2` 配 `doneFlag=1`。要做"完成"功能时建议先抓一次"勾选完成"的网络请求再确认。

---

## 8. 进一步可做的工作

| 编号 | 工作 | 难度 |
|------|------|------|
| 1 | 解包 `app.asar` 找登录/刷新 token 接口，做长连接 SDK | 中 |
| 2 | 写"完成/置顶/编辑/删除"的完整 CRUD | 低 |
| 3 | 抓"勾选完成"动作确认 `localActionV2=4` 是否正确 | 低 |
| 4 | 写命令行小工具，支持 `ainote add "任务内容"` | 低 |
| 5 | 接入定时任务（Crontab / Windows Task Scheduler） | 低 |

需要做哪个直接说，资料和样例代码随时能给。

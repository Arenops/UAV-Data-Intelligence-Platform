# UAV Data Intelligence Platform（无人机数据智能平台）

**版本：V0.1.001** ｜ 完全本地化、零安装的无人机航拍数据浏览与分析平台

3D 地球航线视图（Cesium）+ 媒体墙 + EXIF/SRT 遥测 + 架次统计图表。
**无需 Python / Node.js / 任何第三方依赖**：克隆到任意 Windows 机器，双击 `start_viewer.bat` 即可运行。

在线模式（默认 Esri 卫星底图，需联网）：

![在线模式·默认卫星底图](docs/screenshot-online-satellite.png)

离线模式（内置「离线网格地球」底图，零外网请求）：

![离线模式·网格地球](docs/screenshot-offline-grid.png)

详细介绍见 [数据智能平台介绍.md](数据智能平台介绍.md)。

## ✨ 核心功能

- **3D 地球航线视图**：190 个架次按地理位置投影到 3D 地球，点选查看航线轨迹与覆盖范围
- **媒体墙 + 按需缩略图**：服务端 System.Drawing 实时生成缩略图（LRU 内存缓存），点击全屏看原图
- **遥测数据提取**：照片 EXIF/XMP（GPS、海拔、云台姿态、RTK、激光测距）+ 视频 SRT 逐时刻轨迹
- **统计图表**：架次数、机型分布（M3M/M4T）、RTK 固定解占比、激光测距有效率等（Chart.js）
- **可完全离线**：Cesium 1.124 引擎已随仓库本地化（`vendor\`），并提供「离线网格地球」底图

## 🚀 快速开始

```text
1. 克隆（或下载 ZIP 解压）本仓库到任意目录
2. 将 DJI 媒体数据放到数据根目录（默认 C:\Data\20261130；仅浏览 JSON 索引时可不放）
3. 双击 start_viewer.bat → 浏览器自动打开 http://127.0.0.1:8787/
```

指定数据根目录启动：

```bat
start_viewer.bat D:\UAVData
```

手动启动服务器（等价效果）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File server.ps1 -Port 8787
```

> 仓库已附带 `data\` JSON 索引（190 架次 / 46,102 张照片遥测 / 601 条视频轨迹），
> 克隆后即可直接浏览全部架次与遥测；媒体原图（TB 级）不随仓库分发，放入数据根目录后
> 缩略图与原图查看自动生效。

## 📦 环境要求

| 项目 | 要求 |
|------|------|
| 操作系统 | Windows 7 SP1 及以上（实测 Win10/11） |
| PowerShell | 5.1+（系统自带，无需安装；兼容 7.x） |
| 浏览器 | 任意现代浏览器（Chrome / Edge / Firefox） |
| 第三方依赖 | 无（无需 Python / Node.js / npm） |
| 网络 | 可完全离线（Cesium 已本地化 + 离线底图）；仅默认 Esri 卫星底图需联网 |

## 📁 目录结构

```text
├── start_viewer.bat        一键启动（双击运行）
├── server.ps1              本地服务器（静态文件 + 缩略图/原图 API，内嵌 C# 运行时编译）
├── extract_telemetry.ps1   遥测提取器（EXIF/XMP/SRT → JSON 索引）
├── index.html              前端入口
├── app.js                  前端逻辑（航线/媒体墙/图表）
├── styles.css              样式
├── favicon.ico             站点图标
├── vendor\                 本地化 Cesium 1.124（离线 3D 引擎，374 个文件）
├── data\                   JSON 索引（随仓库分发，开箱即浏览）
│   ├── photos.json         照片遥测（列式存储，13.4 MB）
│   ├── videos.json         视频 SRT 轨迹（1.0 MB）
│   ├── flights.json        架次聚合统计（190 架次）
│   └── summary.json        全局摘要
└── docs\                   README 截图
```

## ⚙️ 参数

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `-DataRoot` | `C:\Data\20261130` | 媒体数据根目录（其下为 DJI_* 架次子目录） |
| `-WebRoot` | 脚本所在目录 | Web 静态文件根目录（自动取脚本位置，可移植） |
| `-Port` | `8787` | 监听端口（仅绑定 127.0.0.1，不对外暴露） |

`extract_telemetry.ps1` 另支持 `-OutDir`（索引输出目录，默认脚本同级 `data\`）。

## 🔄 新一批数据如何建索引

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File extract_telemetry.ps1 -DataRoot D:\UAVData
```

实测 1.3 TB / 63,092 个文件（46,102 张照片 + 604 个 SRT）约 20 秒完成提取，
输出覆盖 `data\` 下 4 个 JSON 文件。

## ⚠️ 维护注意（重要）

**两个 `.ps1` 文件必须以「UTF-8 带 BOM」编码保存。**

原因：Windows PowerShell 5.1 对无 BOM 的 `.ps1` 按 ANSI/GBK 解码，
文件中的中文注释会变成乱码并"吞掉" `param()` 块，导致参数绑定**静默失败**
（不报错，但所有参数取默认值或解析错乱）。用记事本/VS Code 编辑后保存时
请确认编码为「UTF-8 with BOM」（VS Code 右下角可选择）。

## 已知限制

1. **默认底图需联网**：页面默认使用 Esri 在线卫星影像；内网/断网环境请在底图下拉框
   切换「离线网格地球（零外网）」，此时所有请求（含 3D 引擎）均只访问本机。
2. **缩略图冷启动**：首次浏览某架次时缩略图实时生成，速度取决于磁盘与 CPU；
   之后命中 LRU 内存缓存即秒开。
3. **单用户设计**：服务器仅监听 127.0.0.1，适合单机使用；缩略图 API 无鉴权，
   如需团队共享请自行评估后再改监听地址。

## 🏷️ 版本

- **V0.1.001** — 首个发布版本：3D 航线视图 + 媒体墙 + 遥测提取 + 统计图表；
  Cesium 本地化与离线网格底图；随仓库附带 190 架次 JSON 索引。
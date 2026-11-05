# Codex 连接监测器

**授权：允许非商业二改，须署名 SuiSuiNian721 并标注修改；禁止商用。** 原作者保留依法追究侵权责任的权利。[完整许可证](LICENSE) · [作者与第三方声明](NOTICE.md) · [AI 必须向使用者告知的内容](AGENTS.md)

点击图形启动器打开 Codex 或检测面板，用本地网页查看网络证据、文字接收速度和每轮用量。启动器提供代理接入、缓存准备和后台连接监视。

![蓝粉星光图形启动器](media/launcher-gui.png)

## 新版能看什么

- **图形启动入口**：双击 `Codex启动器.exe`，点击「启动 Codex」或「打开检测面板」。蓝粉星光配色，进度和结果显示在窗口内，可展开详细输出。
- **四项网络证据**：分别查看本地网络对照、本机代理、代理对照路径和 ChatGPT 站点探测，区分端口、CONNECT、TLS 与目标 HTTP 响应，并回看最近的变化。
- **首 token 等待与每轮用量**：查看首 token 等了多久、整轮用了多久，以及输出和推理各用了多少 token。
- **正在接收的文字速度**：回答输出时，显示最近 3 秒收到文字的速度，单位为字符/s。
- **消息完成后的平均字速**：一条消息输出完后，查看它在输出阶段的平均字符/s。
- **并行任务独立查看**：按会话与轮次分别显示指标，选中后保持固定；列表默认最新优先，也可切换最早优先。
- **任务关键词检索**：按会话标题、子任务昵称、模型或编号查找当前采集记录；子任务会标明所属会话。
- **同模型趋势和历史记录**：按模型筛选，比较同模型最近 12 轮的整轮平均 token/s，并回看每轮的耗时、用量和消息均速。
- **关掉网页也继续采集**：启动 Codex 后在后台记录统计，需要看数据时再打开面板。
- **跟随系统代理变化**：系统代理地址改变后，经过启动器固定入口的新连接会使用新地址。

[![面板版介绍](https://raw.githubusercontent.com/SuiSuiNian721/codex-connection-monitor/2026.10.06-panel/media/poster.png)](https://github.com/SuiSuiNian721/codex-connection-monitor/releases/download/2026.10.06-panel/video2-panel-xiaoyi.mp4)

[视频 2：面板与测速](https://github.com/SuiSuiNian721/codex-connection-monitor/releases/download/2026.10.06-panel/video2-panel-xiaoyi.mp4) · [中文字幕](https://github.com/SuiSuiNian721/codex-connection-monitor/blob/2026.10.06-panel/media/subtitles.srt)

## 下载哪一版

需要网页面板和字速统计，下载面板版。只需要代理启动和后台连接监视，可以继续用轻量版。

| 版本 | 需要安装 | 下载 |
|---|---|---|
| 面板版 2026.11.04-panel | PowerShell 7、Node.js 20+ | [面板版 Windows ZIP](https://github.com/SuiSuiNian721/codex-connection-monitor/releases/download/2026.11.04-panel/Codex-Connection-Monitor-Panel-Windows-20261104.zip) |
| 轻量版 2026.10.13-lite | PowerShell 7 | [轻量版 Windows ZIP](https://github.com/SuiSuiNian721/codex-connection-monitor/releases/download/2026.10.13-lite/Codex-Connection-Monitor-Lite-Windows-20261013.zip) |

两版都需要已安装并登录的 Windows 版 Codex，以及可用的本机系统代理。

## 11 月 4 日更新了什么

- **用鼠标启动和查看面板**：图形入口不先打开命令窗口；运行时防止重复点击，失败后可以查看输出并重试，重复打开会显示已有启动器。
- **进度集中显示**：缓存准备、等待窗口和错误提示显示在启动器内，后台中文输出按 UTF-8 接收。
- **关闭启动器后继续运行**：关闭窗口保留 Codex 和监测；正在进行的启动操作会自然完成。
- **网络状态有更明确的依据**：区分代理 CONNECT 拒绝与目标 HTTP 响应，展示 TLS 校验、公开证书和各阶段耗时。403、429、5xx 均按收到的响应说明，不直接当作断网。
- **窗口唤起前准备完整环境**：已有可用窗口时直接还原；可能产生新实例的唤起路径会先准备缓存、固定代理入口和采集接线，并核对进程交接。
- **等待窗口期间也准备监测**：性能面板提前就绪；只有确认后台主进程绑定原入口后，才恢复连接监测。

本次更新 Windows 面板版。轻量版继续提供 2026.10.13-lite；两版保留独立下载。网络探测只核对指定静态目标和传输步骤，不能证明每个 Codex 请求走了同一路径，也不能证明模型任务成功。

[完整更新说明](docs/2026.11.04-更新说明.md) · [旧版下载](https://github.com/SuiSuiNian721/codex-connection-monitor/releases)

## 面板版怎么用

1. 安装上表对应的软件，确认 `pwsh.exe` 和面板版需要的 `node.exe` 可用；打开自己的代理客户端并启用系统代理。
2. 将 ZIP 完整解压，双击 `Codex启动器.exe`，点击 **启动 Codex**。
3. 想看数据时，点击 **打开检测面板**；面板可独立打开。`启动 Codex（代理）.cmd` 也会打开同一图形入口，`打开性能监测面板.cmd` 可直接打开面板。

实时字速从下一次通过面板版入口正常启动 Codex 开始记录。已有会话可以先查看历史数据；关闭网页不会停止后台采集。

更新已有面板版时，先关闭图形启动器，再将新版文件完整覆盖到原面板目录，点击 **打开检测面板**；启动器会核对并更新独立监测后台。新版代理与实时采集接线在下次正常启动 Codex 时生效。

两版分别解压到不同目录，仍共用原来的登录和聊天。换目录或版本时，先保存工作，正常退出 Codex 并结束旧面板服务，再从所选目录启动。

## 使用提示

- 面板顶部的状态表示网页与本地采集器是否连接；外部网络要看四项诊断结果。
- TLS 校验通过表示证书符合当前信任配置；静态目标响应和启动参数均不能替代逐请求流量核对。没有匹配的监测会话时，会注明未绑定 Codex。
- 两种字速都按本机收到的文字计算。实时卡按 3 秒窗口平滑，约每 250 毫秒读取；等待、完成、过期和来源未提供会分别说明，不用 0 冒充缺失值。
- 系统代理变化会影响新连接，已有连接仍可能需要重连。网络恢复后，请在 Codex 中确认任务是否继续。
- 统计在本机完成。监测器使用统计信息和已有会话标题，不另存聊天正文，也不额外调用模型。

[面板与统计说明](README-PerformanceMonitor.md) · [代理说明](README-ProxyRouting.md) · [恢复辅助说明](docs/恢复辅助说明.md) · [源码构建与验证](docs/开发验证说明.md) · [项目许可证](LICENSE) · [第三方许可证](licenses)

# Voxim 作者工具

仅供开发作者使用。Python 3.10+ 标准库，执行离线工具还需要 Linux 或 WSL 中已准备好的服务端工程。根目录运行以下命令。

```sh
python tools/voxim_author_mcp/server.py --list-tools
python tools/voxim_author_mcp/server.py --call voxim_materials_show '{"material_id":11}'
python -m unittest discover -s tools/voxim_author_mcp -p "test_*.py" -v
```

## 验证边界与实现依据

测试在当前双仓工作树运行，结果输出到终端。用真实子进程往返两种帧，检查 UTF-8 字节长度、通知静默、工具集合和错误分层。串行请求临时回环 TCP 替身，测试结束关闭监听并回收线程。替身仅证明客户端、SDK 和服务端的路径、参数和冲突诊断传递，不验证 UE 渲染或在线写入。设置 VOXIM_AUTHOR_INTEGRATION=1 启用真实 Linux CLI，读取材料 11、魔法目录、总规 Schema 和仓内青岚创世包，未启用时明确跳过。仅在 test 环境已构建且版本匹配时使用 VOXIM_AUTHOR_NO_COMPILE=1。

按 [MCP stdio](https://modelcontextprotocol.io/specification/2025-03-26/basic/transports) 用换行分隔消息，按 [工具规范](https://modelcontextprotocol.io/specification/2025-03-26/server/tools) 区分协议错误与执行失败，遵循 [JSON-RPC 2.0](https://www.jsonrpc.org/specification) 的通知和请求标识规则。为兼容旧宿主，额外接受 [LSP 基础协议](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#baseProtocol) 的 Content-Length 字节帧，按收到的帧回应。串行执行以保持草稿编辑顺序。

## 接入

将 [示例配置](mcp-config.example.json) 的绝对路径改为本机路径，合并进 MCP 宿主配置。默认使用脚本所在仓库、UE 回环 18090、Auth 回环 4000。设置 VOXIM_PREFAB_API_PORT 可改端口，完整 URL 优先。Windows 上通过 wsl.exe --exec 运行离线脚本，路径以独立 argv 传递。仅对受信任的作者宿主开放，工具可写文件、发布和施工。详见[外部 AI 手册](../../docs/30-reference/authoring/external-ai-api.md)。

`--list-tools` 输出工具数组，`--call` 接受 JSON 对象，成功输出原始 JSON，失败输出诊断 JSON 并返回 1。Windows PowerShell 5.1 会剥离原生命令的内层引号，可用以下形式。

```powershell
python --% tools/voxim_author_mcp/server.py --call voxim_materials_show "{\"material_id\":11}"
```

协议支持 2024-11-05 和 2025-03-26。通知无回复。未知工具或参数格式不匹配返回 -32602。执行错误在 tools/call 的 isError 与 content[0].text 内，文本是 JSON。工具签名由 server.py 注册表提供，Prefab 批操作引用仓内 Schema，业务校验由 UE 和 Linux 入口负责。

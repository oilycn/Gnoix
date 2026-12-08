# 影幕 Mac JAR 运行时桥接

让 iOS 上的 **影幕** 播放 `csp_*` JAR / DEX / Guard 加固源（例如嗷呜 `aowu.json`）。

原理：在常开的 Mac 上运行 [Yingxia](https://github.com/jo32/tvbox-silicon) 的 JavaHost
（OpenJDK + unidbg/Unicorn），把 JAR 源包装成影幕认识的 T4 HTTP 接口：

```
iPhone 影幕  ──HTTP──>  Mac bridge.py  ──stdin + responses/ 文件──>  JavaHost（JVM + Unicorn）
```

> JavaHost 来自 Yingxia，许可证 **GPL-3.0**。本目录只包含启动脚本；运行时在本机编译，
> 不随仓库提交。`YingMuPlugin.gnoixplugin` 不包含任何 Yingxia 代码，只通过 HTTP 调用桥接。
> 对外分发桥接本体或含桥接的整合包时，必须遵守 GPL-3.0（见文末「许可与分发」）。

## 1. 安装运行时（只需一次）

要求：macOS、JDK 17+（推荐 21）、Python 3、git、curl。

```bash
cd /Users/oily/Desktop/GNOIX
./scripts/yingmu_bridge/setup.sh
```

脚本会：

1. 下载 Maven（如果没有）；
2. 浅克隆 Yingxia 到 `build/yingmu-runtime-src/`；
3. 编译 JavaHost；
4. 把 `host.jar` 和 `lib/` 安装到 `build/yingmu-bridge/`。

首次编译需要下载 Maven 依赖，几分钟。

## 2. 启动桥接

前台运行（调试用）：

```bash
python3 scripts/yingmu_bridge/bridge.py --host 0.0.0.0 --port 9980
```

看到 `影幕桥接已启动` 后，在浏览器访问：

```
http://127.0.0.1:9980/health
```

返回 `{"ok": true}` 即正常。

查看 Mac 局域网 IP：

```bash
ipconfig getifaddr en0
```

假设是 `192.168.1.23`，iPhone 上填：

```
http://192.168.1.23:9980
```

## 3. 后台常驻（推荐）

```bash
./scripts/yingmu_bridge/install_launch_agent.sh
```

会安装并启动 `~/Library/LaunchAgents/com.gnoix.yingmu-bridge.plist`。
LaunchAgent 会通过 `/usr/bin/caffeinate -imsu` 保持 Mac 系统不休眠（允许屏幕休眠）。
日志：

```
~/Library/Logs/yingmu-bridge.log
~/Library/Logs/yingmu-bridge.err.log
```

停止：

```bash
launchctl unload ~/Library/LaunchAgents/com.gnoix.yingmu-bridge.plist
```

## 4. 在影幕里配置

1. iPhone 和 Mac 连同一个 Wi-Fi。
2. 影幕 → 设置 → 影幕源 → 导入订阅源。
3. 在「导入订阅源」页面顶部的 **JAR 桥接** 卡片里填 `http://<Mac IP>:9980`，点“测试连接”。
4. 导入 `https://9763.kstore.vip/aowu.json`。
5. 解析结果里会显示「已配置 JAR 桥接：85 个 JAR 源将通过 … 运行」。
6. 默认会勾选这些 JAR 源，点「导入所选源」。
7. 回到首页选源即可。

如果之前已经导入过，删除旧的嗷呜源后重新导入一次；或者直接在源管理里重新导入。

## 5. 注意事项

- Mac 必须保持开机、不休眠、和 iPhone 在同一局域网。
- 首次打开某个 JAR 源需要下载 DEX、解密和加载 native guard，可能要几十秒到几分钟；之后会快很多。
- 部分源需要网盘登录（阿里/夸克/115 等），未登录时只能看到部分内容。
- 部分源返回 `ETH-...` 等加密播放串，影幕播放器不一定能直接解；可以换同源的其他线路。
- macOS 防火墙首次会询问是否允许 Python/Java 接受连接，选择允许。
- 只建议在可信局域网使用；不要把 9980 映射到公网。需要远程访问时请在 `bridge.py` 加 `--token`，并在影幕的桥接 Token 里填同一个值。

## 6. 故障排查

| 现象 | 处理 |
| --- | --- |
| `/health` 打不开 | 桥接没启动，或端口被占用；看日志 |
| 影幕提示连接失败 | iPhone 和 Mac 不在同一 Wi-Fi；防火墙拦截；IP 填错 |
| 能连接但源空白 | 源本身需要网盘登录，或该线路失效；换其他源试试 |
| 首次请求很慢 | 正常，JVM/DEX/native guard 冷启动；等待并重试 |
| 想换端口 | 修改启动参数和影幕里的桥接地址 |

## 7. 相关文件

- `bridge.py` — HTTP 桥接服务
- `setup.sh` — 编译安装 JavaHost
- `install_launch_agent.sh` — 后台常驻
- `smoke_test.py` — 冒烟测试（搜索/详情/播放/批量）
- `build/yingmu-bridge/` — 运行时（gitignore）

## 8. 桥接优化

- 1.5 起移除 JAR→JS 转换（`/convert`、LLM、CFR、Node 验收），桥接只保留 JAR 运行时与搜索/详情/播放代理。
- 默认 Token：`yingmu-bridge-7f3c9a1e2b6d4c80`。影幕端默认已填；公网部署请改成自己的长随机串。
- `/t4`、`/upstream`、`/metrics` 都需要 Token；`/health` 保持开放用于探活。
- `/health` 返回 `java` 和 `queue`，JavaHost 不可用时返回 503，影幕会自动切备用桥接。
- 搜索/详情/播放结果有 TTL 缓存，相同请求会合并；重复搜索通常 0.1 秒内返回。
- `/metrics` 查看每个源的成功/失败/平均耗时。
- `POST /metrics/reset`（需 Token）：清空按源统计和自适应超时记忆，所有源恢复冷启动 20 秒；影幕「桥接指标」右上角也有「重置」按钮，会同时清空本机源冷却。
- `/upstream` 改为流式转发，视频不会整段读进 Python 内存。
- 搜索超时：冷启动 20 秒；已加载的源按最近成功耗时自适应（8–20 秒，Mac/Linux 同一套代码）。详情/播放 120 秒。连续 5 次 JavaHost 超时会自动退出交给 launchd 重启。
- `GET /warm`（需 Token）：影幕打开搜索页时调用，后台预热最近用过的 JAR，接口立刻返回；有搜索进行时会自动让位。
- JAR 缓存的键包含 `;md5;` 指纹：上游更新 JAR 后会自动重新下载，不再永远吃旧缓存。
- `public_base` 会读取 `Forwarded` / `X-Forwarded-Proto` / `X-Forwarded-Host`，挂在 HTTPS 反代后面时 `/upstream` 也会生成 `https://` 地址。
- 客户端已在跨源搜索里使用 `/batch`（每批 5 个源合并成一次请求），并用 `/metrics` 把已知坏源排到后面。
- 可通过 `YINGMU_BRIDGE_ALLOWED_JAR_HOSTS=host1,host2` 限制 JAR 下载域名；默认不限制。

## 9. Docker / 批量接口

### Docker

```bash
./scripts/yingmu_bridge/setup.sh
docker compose -f scripts/yingmu_bridge/docker-compose.yml up -d --build
```

公网部署必须改 `docker-compose.yml` 里的 Token，并在影幕里填同一个值。
容器内使用 `yingmu` 用户，不在 root 下执行 JAR。

### `/batch`

可选的服务端批量搜索接口，给后续客户端使用：

```bash
curl -X POST http://127.0.0.1:9980/batch \
  -H 'Authorization: Bearer <token>' \
  -H 'Content-Type: application/json' \
  -d '{"wd":"庆余年","sources":[{"api":"csp_GuaziAmns","key":"Guazi","ext":"Guazi","spider":"https://...jar"}]}'
```

返回：

```json
{"results":[{"key":"Guazi","status":200,"payload":{...},"elapsed":1.2}]}
```

单次最多 32 个源，内部仍限制 5 路并发。

影幕客户端在「跨源搜索」时已经接入：一批 5 个 JAR 源只发一次 `/batch`，
省掉 5 次 HTTP 往返；非 JAR 源或 `/batch` 失败时自动退回逐源 `/t4`。

## 10. 许可与分发

桥接运行时（`host.jar`、`lib/`）来自 [Yingxia](https://github.com/jo32/tvbox-silicon)，许可证 **GPL-3.0**。

- 本仓库只保存启动脚本，`setup.sh` 在你自己的机器上编译运行时，仓库不包含 GPL 代码。
- `YingMuPlugin.gnoixplugin` 与桥接是**独立进程 + HTTP 接口**，插件内不含 Yingxia 代码，因此插件本身不因链接而受 GPL 约束。
- 如果你把「桥接 + 运行时 + 安装包」整体打包分发给其他影幕用户，就属于分发 GPL 程序，需要按 GPL-3.0 提供对应源码与许可声明。
- 只分发插件、让用户自己按本文档部署桥接，可以避开这个约束。
- 商业分发或闭源整合包请先联系 Yingxia 作者确认授权。

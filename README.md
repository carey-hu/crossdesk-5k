# crossdesk-5k

[CrossDesk](https://github.com/kunkundi/crossdesk) 的非官方自动构建：把被控端的视频编码上限从 3840×2160 提高到 5120×2880。另外有两处改动：没接显示器的 Mac 可以用 Retina 和 5K 的虚拟显示器；配置后，应用内更新走本仓库自己的更新通道。其余与上游发布版一致。

构建两个安装包：

| 平台 | 文件 |
| --- | --- |
| Windows x64（带 NVENC / AMF 硬件编码） | `crossdesk-win-x64-<版本>-5k.exe` |
| macOS Apple 芯片 | `crossdesk-macos-arm64-<版本>-5k.pkg` |

macOS 只构建 Apple 芯片版，不构建 Intel 版。

## 工作方式

GitHub Actions 每小时检查一次上游的最新发布版。GitHub 的定时触发会延迟，偶尔会丢，所以实际间隔可能是几个小时。发现还没构建过的版本时：

1. 检出上游对应标签的源码和 MiniRTC 子模块；
2. 运行 [`patch-5k.ps1`](patch-5k.ps1) 修改 MiniRTC，运行 [`patch-app.ps1`](patch-app.ps1) 修改 CrossDesk 应用本身；
3. 按上游自己的 Windows / macOS 构建步骤编译、打包；
4. 把安装包发布到本仓库的 [Releases](../../releases)，标签为 `<上游标签>-5k`；
5. 配置了更新通道时，把签名的更新清单和安装包发布到更新站点。

各平台互不影响：某个平台构建失败时，其余平台照常发布，下次运行只补缺失的那个。

补丁按源码内容匹配，不依赖行号。上游改动了相关代码导致匹配不上时，构建会直接失败，不会发布未打补丁的安装包。

打完补丁后，脚本还会在 MiniRTC 源码里查找其余写明 3840×2160 的地方。出现脚本不认识的新位置时，构建同样失败，以免上游在别处新增 4K 限制后，安装包悄悄退回 4K。这项检查只认常见写法，只看 MiniRTC，不看 CrossDesk 应用本身。构建因此失败时，按报错列出的位置逐行确认：是新的限制就补进补丁，无害就加进 `patch-5k.ps1` 的 `$Known4K` 列表。

## 补丁内容

| 文件（MiniRTC） | 改动 |
| --- | --- |
| `src/media/resolution_adapter/video_resolution_limit.h` | `kMaxVideoPixels`：`3840 * 2160` → `5120 * 2880` |
| `src/api/screen_bitrate.h`（上游 v1.7.10 起） | 高画质的像素上限：`3840 * 2160` → `5120 * 2880`；码率档位表 `kScreenBitrateTiers` 末尾增加 5120×2880 一档 |
| `src/media/resolution_adapter/resolution_adapter.cpp`（上游 v1.7.9 及更早） | 分辨率阶梯 `kResolutionSteps` 末尾增加 `{5120, 2880}` |
| `src/transport/web_video_limits.cpp` | 浏览器控制端保持 4K 上限 |

脚本按源码里有没有 `src/api/screen_bitrate.h` 判断上游是哪种结构，两种都能打。

4K 及以下画面的码率上限没有改动。上游从 v1.7.10 起按分辨率档位设定码率，档位之间按直线取值；补丁加的 5K 一档沿着上游最后两档（1440p 到 4K）的直线往上延伸，不另外定数值。按上游 v1.7.10 的档位表，5K 在 60 帧时推荐 72 Mbps、上限 98 Mbps（4K 是 50 / 64）。上游调整档位表时，5K 这一档跟着变；上游自己在 4K 之上加了档位时，构建会失败，需要重新确认补丁。实际码率仍受网络和应用里的带宽设置限制。

| 文件（CrossDesk） | 改动 | 匹配不上时 |
| --- | --- | --- |
| `apps/desktop/src/platform/macos/virtual_display/headless_display.mm` | 无头 Mac 的虚拟显示器打开 HiDPI，上限提到 5120×2880 | 跳过这组改动并给出警告，构建继续 |
| `apps/desktop/src/version_checker/version_checker.h` | 更新检查地址换成本仓库的更新站点（仅在配置了更新通道时） | 构建失败 |
| `apps/desktop/src/updater/update_core.cpp` | 安装包下载源换成本仓库的更新站点（仅在配置了更新通道时） | 构建失败 |

每组改动要么全部应用，要么都不应用。被跳过的改动会写在该版本 Release 的说明里。

## 无头 Mac 的 Retina 与 5K

Mac 没接显示器时，CrossDesk 会自己建一块虚拟显示器。上游把它固定为普通分辨率（非 HiDPI），最大 3840×2160，所以无头的 Mac 既没有 Retina 效果，也到不了 5K。

本仓库的构建把这块虚拟显示器改为 HiDPI，像素上限提到 5120×2880。预期的分辨率选项：

| 远端分辨率 | 实际像素 | 效果 |
| --- | --- | --- |
| 1920×1080（默认） | 3840×2160 | Retina |
| 2560×1440 | 5120×2880 | Retina，5K |
| 3840×2160、5120×2880 | 与分辨率相同 | 普通分辨率，界面元素很小 |

- 只影响无头时的虚拟显示器。接了真实显示器、显示器诱骗器或其他虚拟显示器软件时，CrossDesk 不建这块屏，这项改动不起作用。隐私屏用的虚拟显示器保持上游的普通分辨率。
- macOS 拒绝 HiDPI 配置时，退回上游的普通配置。
- 默认分辨率的实际像素从 1920×1080 变成 3840×2160，占用的带宽和编码开销相应增加。
- 这项改动用的是 macOS 的私有接口，没有在真机上验证过。升级后先在一台无头 Mac 上确认画面、光标和帧率正常。

## 应用内更新通道

上游的应用内更新只认上游自己的服务器和安装包。按下面配置后，本仓库的构建改为：

- 向 `https://<更新站点>/version.json` 检查新版本，只有本仓库的 5K 版编译完成后才会提示更新；
- 点更新时从 `https://<更新站点>/` 下载本仓库的安装包；
- 只安装带本仓库签名的更新。清单里每个安装包的大小和 SHA-256 用 Ed25519 私钥签名，公钥编译在应用里。

更新站点由 GitHub Pages 提供，内容是 [`make-update-manifest.mjs`](make-update-manifest.mjs) 生成的 `version.json` 和当前版本的两个安装包。

### 配置

1. 生成签名密钥（Git Bash、macOS 或 Linux）。第二条命令输出的 64 位十六进制串是公钥：

   ```bash
   openssl genpkey -algorithm ED25519 -out crossdesk-update-key.pem
   openssl pkey -in crossdesk-update-key.pem -pubout -outform DER | tail -c 32 | xxd -p -c 64
   ```

2. 在仓库的 Settings → Secrets and variables → Actions 里添加：

   | 类型 | 名称 | 值 |
   | --- | --- | --- |
   | Variable | `CROSSDESK_5K_UPDATE_HOST` | 更新站点的域名，例如 `update.example.com`，不带 `https://` |
   | Variable | `CROSSDESK_UPDATE_PUBLIC_KEY` | 上一步的公钥 |
   | Secret | `CROSSDESK_UPDATE_PRIVATE_KEY` | `crossdesk-update-key.pem` 的全部内容 |

   两个 Variable 要么都设，要么都不设；只设一个时构建会报错。都不设时，构建保持上游的更新通道。

3. 在 Settings → Pages 里把 Source 设为 **GitHub Actions**，Custom domain 填更新站点的域名。
4. 在域名的 DNS 里加一条 CNAME：更新站点的域名指向 `<GitHub 用户名>.github.io`。先做第 3 步再加 DNS，避免域名被别人的 Pages 站点占用。证书签发后在 Pages 设置里勾选 Enforce HTTPS。
5. 用 `force` 手动运行一次 **Build CrossDesk 5K**。这次构建出的安装包才带有更新通道；发布后更新站点会自动上线。
6. 在每台机器上手动安装一次这个版本。之后的版本在应用内更新。

私钥要离线备份并妥善保管：拿到它的人可以让所有机器在点更新后装上任意程序；丢失后只能换一对密钥重新构建，再在每台机器上手动安装一次。

### 点更新时的授权

- **Windows 不再弹 UAC。** 安装版的 CrossDesk 本身就以管理员身份运行：程序清单要求管理员权限，开机自启的计划任务也用最高权限启动它。更新助手由它启动，继承这份权限。
- **macOS 弹一次管理员密码框。** 它出现在应用退出之前，通过远程会话点更新时可以直接输入。

更新时应用会退出、安装、再自动打开，远程会话在这期间断开，之后可以重新连接。以上是按上游源码得出的，没有在真机上验证过：升级到带更新通道的版本后，先在一台机器上通过远程会话点一次更新，确认能装完并重新连上，再推广到其他机器。

### 限制

- **两个平台的安装包都发布后，更新通道才前进。** 应用要求清单里每个平台的版本一致。某个平台构建失败时，另一个平台也暂时收不到应用内更新，可以从 Releases 手动下载。
- **同一个上游版本重新构建不会下发。** 应用只比较版本号。修了补丁后重新构建的同版本安装包，要手动安装。
- 更新通道只会前进：站点上已有更新的版本时，旧版本不会覆盖它。

## 手动构建

在 Actions 页面运行 **Build CrossDesk 5K**：

- `upstream_tag`：指定上游发布标签，留空为最新版；
- `force`：该版本已构建过时强制重新构建；
- `only`：只构建 `windows` 或 `macos`，默认 `all`；
- `dry_run`：只编译，安装包留在这次运行的 Artifacts 里，不发布 Release，也不动更新站点。改了补丁后先用它在分支上验证能否编译；
- `publish_site`：没有需要构建的平台时，也重新发布一次更新站点。

## macOS 固定签名

macOS 把“屏幕录制”和“辅助功能”权限记在应用的签名上。上游在没有 Developer ID 时打的是 ad-hoc 签名，每次构建都不一样，所以每次升级都要重新授权。

本仓库用一张自签名证书给每一版 macOS 应用签名，应用的签名要求因此固定为：

```
identifier "cn.crossdesk.app" and certificate leaf = H"3bfe3c18854f990fd771e177a488811cf733c3a6"
```

同一张证书签出的版本之间升级，权限会保留。

- 证书和口令放在仓库的 Actions 加密变量 `MACOS_SIGN_P12_BASE64`、`MACOS_SIGN_P12_PASSWORD` 里。两个变量都不存在时，构建退回 ad-hoc 签名。
- [`mac-fixed-sign.sh`](mac-fixed-sign.sh) 在打包前导入证书，并把上游脚本里的 ad-hoc 签名请求换成这张证书；上游脚本本身不改。
- [`mac-verify-signature.sh`](mac-verify-signature.sh) 检查打好的应用：配置了证书却没有用它签名时，构建失败，不会发布。
- Actions 里的 **Test macOS fixed signing** 用两分钟验证证书在 macOS 构建机上能用，换证书后先跑它。
- 这不是苹果签发的证书，也没有公证：首次打开仍会被 Gatekeeper 拦截。
- 换证书后签名要求随之改变，需要在 Mac 上重新授权一次。

## 安装

只需要在**被控端**安装；控制端（包括官方的 iOS / Android 客户端）用官方版本即可，协议没有改动。

安装包没有微软或苹果的开发者签名：

- Windows 可能提示未知发布者。
- macOS 的 pkg 没有 Developer ID 签名和公证，直接双击会被拦截，需要在访达里右键选择“打开”，或到“系统设置 → 隐私与安全性”里点“仍要打开”。
- macOS 从官方版或 ad-hoc 签名的旧版换到固定签名的版本时，要重新授权一次：退出 CrossDesk，在终端执行下面两条，再打开 CrossDesk 重新授予“屏幕录制”和“辅助功能”。之后在固定签名的版本之间升级不用再做。

```bash
tccutil reset ScreenCapture cn.crossdesk.app
tccutil reset Accessibility cn.crossdesk.app
```

升级方式取决于构建时有没有配置更新通道：

- 配置了：应用内提示的是本仓库的新版本，点更新即可，见上面的“应用内更新通道”。
- 没配置：构建不带更新验签公钥，不会在应用内自动安装更新，因此不会被官方版本覆盖。应用仍会提示上游有新版本，但下载链接指向官方安装包，不要点；要升级时从本仓库的 Releases 下载新版本安装。

## 许可

CrossDesk 使用 GPL-3.0，MiniRTC 使用 LGPL-3.0。本仓库的脚本以 [GPL-3.0](LICENSE) 发布；发布的安装包对应的完整源码为上游相应标签加上本仓库的补丁，每个 Release 的说明里都列出了上游提交和实际 diff。

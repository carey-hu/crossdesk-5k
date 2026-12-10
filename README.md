# crossdesk-5k

[CrossDesk](https://github.com/kunkundi/crossdesk) 的非官方自动构建：把被控端的视频编码上限从 3840×2160 提高到 5120×2880，其余与上游发布版一致。

构建两个安装包：

| 平台 | 文件 |
| --- | --- |
| Windows x64（带 NVENC / AMF 硬件编码） | `crossdesk-win-x64-<版本>-5k.exe` |
| macOS Apple 芯片 | `crossdesk-macos-arm64-<版本>-5k.pkg` |

macOS 只构建 Apple 芯片版，不构建 Intel 版。

## 工作方式

GitHub Actions 每天检查两次上游的最新发布版。发现还没构建过的版本时：

1. 检出上游对应标签的源码和 MiniRTC 子模块；
2. 运行 [`patch-5k.ps1`](patch-5k.ps1) 修改 MiniRTC；
3. 按上游自己的 Windows / macOS 构建步骤编译、打包；
4. 把安装包发布到本仓库的 [Releases](../../releases)，标签为 `<上游标签>-5k`。

各平台互不影响：某个平台构建失败时，其余平台照常发布，下次运行只补缺失的那个。

补丁按源码内容匹配，不依赖行号。上游改动了相关代码导致匹配不上时，构建会直接失败，不会发布未打补丁的安装包。

打完补丁后，脚本还会在 MiniRTC 源码里查找其余写明 3840×2160 的地方。出现脚本不认识的新位置时，构建同样失败，以免上游在别处新增 4K 限制后，安装包悄悄退回 4K。这项检查只认常见写法，只看 MiniRTC，不看 CrossDesk 应用本身。构建因此失败时，按报错列出的位置逐行确认：是新的限制就补进补丁，无害就加进 `patch-5k.ps1` 的 `$Known4K` 列表。

## 补丁内容

| 文件（MiniRTC） | 改动 |
| --- | --- |
| `src/media/resolution_adapter/video_resolution_limit.h` | `kMaxVideoPixels`：`3840 * 2160` → `5120 * 2880` |
| `src/media/resolution_adapter/resolution_adapter.cpp` | 分辨率阶梯 `kResolutionSteps` 末尾增加 `{5120, 2880}` |
| `src/transport/web_video_limits.cpp` | 浏览器控制端保持 4K 上限 |

码率上限没有改动。

## 手动构建

在 Actions 页面运行 **Build CrossDesk 5K**：

- `upstream_tag`：指定上游发布标签，留空为最新版；
- `force`：该版本已构建过时强制重新构建；
- `only`：只构建 `windows` 或 `macos`，默认 `all`。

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

自行构建的版本不带更新验签公钥，不会在应用内自动安装更新，因此不会被官方版本覆盖；要升级时从本仓库的 Releases 下载新版本安装。

## 许可

CrossDesk 使用 GPL-3.0，MiniRTC 使用 LGPL-3.0。本仓库的脚本以 [GPL-3.0](LICENSE) 发布；发布的安装包对应的完整源码为上游相应标签加上本仓库的补丁，每个 Release 的说明里都列出了上游提交和实际 diff。

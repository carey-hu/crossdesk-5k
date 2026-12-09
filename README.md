# crossdesk-5k

[CrossDesk](https://github.com/kunkundi/crossdesk) 的非官方自动构建：把被控端的视频编码上限从 3840×2160 提高到 5120×2880，其余与上游发布版一致。

只构建 Windows x64 安装包（带 NVENC / AMF 硬件编码）。

## 工作方式

GitHub Actions 每天检查两次上游的最新发布版。发现还没构建过的版本时：

1. 检出上游对应标签的源码和 MiniRTC 子模块；
2. 运行 [`patch-5k.ps1`](patch-5k.ps1) 修改 MiniRTC；
3. 按上游自己的 Windows 构建步骤编译、打包；
4. 把安装包发布到本仓库的 [Releases](../../releases)，标签为 `<上游标签>-5k`。

补丁按源码内容匹配，不依赖行号。上游改动了相关代码导致匹配不上时，构建会直接失败，不会发布未打补丁的安装包。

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
- `force`：该版本已构建过时强制重新构建。

## 安装

只需要在**被控端**安装。安装包未签名，Windows 可能提示未知发布者。

自行构建的版本不带更新验签公钥，不会在应用内自动安装更新，因此不会被官方版本覆盖；要升级时从本仓库的 Releases 下载新版本安装。

## 许可

CrossDesk 使用 GPL-3.0，MiniRTC 使用 LGPL-3.0。本仓库的脚本以 GPL-3.0 发布；发布的安装包对应的完整源码为上游相应标签加上本仓库的补丁，每个 Release 的说明里都列出了上游提交和实际 diff。

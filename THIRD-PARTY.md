# 第三方组件

`RamDyn.exe` 来自 v77 的 ImDisk Toolkit 20250206 x64 发行包，用于动态分配内存。其 SHA-256 为 `97e29f5cf28115726a480c5a2289d0c7cda7eca10bee85ab92c6b782971dbe85`。该程序未附带数字签名；本项目在安装与使用前核对该哈希。

发行包由 Chocolatey 社区包取得，内含的上游 ZIP SHA-256 为 `c2105a677ed2269a90565bd4b73b86b9450cfa303673abb978c1eb4ac67e4ba5`，与该包的验证文件一致。上游源码说明未带版权声明的源文件可以不受限制地使用，并且不提供担保。 [ImDisk Toolkit 项目](https://sourceforge.net/projects/imdisk-toolkit/) · [源码归档](https://github.com/harryytm/ImDisk-Toolkit)

RamDyn 源码引用的 ImDisk `imdisk.h` 和 `imdproxy.h` 带有 Olof Lagerkvist 的许可声明；其版权和许可原文保留在 [THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt)。上述源码归档为第三方镜像，发行包来自单独下载的上游构建，未对该二进制进行可复现构建验证。

ImDisk Virtual Disk Driver 由 LTR Data 提供，不包含在本发布包中；工具在未安装时从其官方站点下载并验证安装包签名。其许可证及第三方声明（包括部分 GPL 代码）见 [ImDisk 上游许可文件](https://github.com/LTRData/ImDisk/blob/master/LICENSE.md)。本项目许可不改变这些第三方组件各自的许可。

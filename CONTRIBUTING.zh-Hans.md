# 参与 Tentacle 开发

[English](CONTRIBUTING.md) · **简体中文** · [日本語](CONTRIBUTING.ja.md)  |  [项目首页](README.zh-Hans.md)

请从 `main` 创建工作分支。报告问题时，请注明 macOS 或 iOS 版本，并说明实际表现和预期结果。涉及安全问题请使用[私密报告渠道](SECURITY.zh-Hans.md)。

1. 按照[构建指南](docs/development.zh-Hans.md)准备环境。模拟器和本地 macOS 构建可以使用临时签名。
2. 每次改动聚焦一个目标。修复问题时补充回归测试，修改界面文案时同步更新所有支持的语言。
3. 运行与改动相关的检查。如需调整工程设置，请编辑 `project.yml`，执行 `xcodegen generate`，并提交生成的工程文件。个人签名配置只放在 Git 忽略的文件中。
4. 提交拉取请求，说明行为变化、已运行的测试和仍需实机验证的项目。截图请使用模拟会话数据。

如需调整内嵌依赖，请在[第三方来源](THIRD_PARTY.zh-Hans.md)中注明版本、来源和许可声明。除非另有明确约定，贡献内容采用[项目许可证](docs/license.zh-Hans.md)。

## 文档维护

英文版使用 `name.md`，简体中文版使用 `name.zh-Hans.md`，日文版使用 `name.ja.md`。请同步更新三个版本。只有语言切换栏可以跳转到其他语言，正文链接和返回首页的链接都应保持当前语言。在仓库根目录运行 `python3 scripts/check-docs.py` 检查站内链接和图片。

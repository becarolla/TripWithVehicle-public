# 带车出行 · TripWithVehicle

[MITNC-1.1 · No Capture](LICENSE)

<img src="app/entry/src/main/resources/base/media/trip_icon.png" width="88" alt="带车出行图标" align="right">

**去和回，一起算。** 一款面向 HarmonyOS 的往返出行规划应用。它把人、车、办事地点和最后的停车位置放进同一次计算。

骑电瓶车到家附近健身，刚练完，临时要坐地铁去办事。车停在健身房旁的地铁站，还是多骑一段，停在家门口那一站？晚上只搜「回家」，人可能到家了，车还在另一站。带车出行会在出发前把回去取车的路也算上。

## 能比较哪些走法

| 出行情况 | 比较内容 |
| --- | --- |
| 身边带着电瓶车 | 直接骑、骑到站旁换乘、先把车送回去、办完再取车 |
| 汽车可以留在原处 | 公共交通往返和直接开车往返，后者包括停车后步行和回取 |
| 汽车需要换地方停 | 直接开车与站旁停车换乘，返程回到停车点取原车 |
| 同时有两辆车要移动 | 比较两种车辆归位顺序，分别核对人和每辆车的终点 |

应用先展示可出发的完整往返，再补充另一种走法。比较时可以查看去程、返程、步行距离和换乘情况。执行时按段查看路线，可把当前路段交给花瓣地图。新行程默认使用车辆的默认停放点。

**估时边界**　电瓶车时长采用自行车路线时间乘 0.6 估算。仅有行车时间的参考项不包含停车和步行，不能直接作为完整方案出发。候选点和查询次数有上限，现场停车条件、通行规则与实际班次需要另行确认。

## 项目结构

| 路径 | 内容 |
| --- | --- |
| [app](app) | HarmonyOS Stage 工程，ArkTS 与 ArkUI 页面、行程执行及本机存储 |
| [planner-core](planner-core) | TypeScript 规划器、候选发现、往返校验、地图适配和离线测试 |
| [server](server) | 可选的 Python 聚合计数接收端。客户端默认未配置上传 |
| [releases/pilot/spec](releases/pilot/spec) | 客户端与接收端共用的统计字典 |
| [research/car-decision.cjs](research/car-decision.cjs) | 汽车场景的合成测试数据 |

从 [算法说明](ALGORITHM-SPEC.md) 和 [规划接口](planner-core/API.md) 了解搜索预算、车辆位置状态和接驳约束。实现入口是 [JourneyService.ts](planner-core/src/JourneyService.ts)。

## 先跑离线测试

在仓库根目录执行以下命令。此版本使用 Node.js 24 和 TypeScript 4.9.5 验证。规划核心测试使用合成地图响应，无需手机或地图账号。

```sh
npm --prefix planner-core install
npm --prefix planner-core test
```

[效率测试](planner-core/tests/search-efficiency.cjs) 对比不同站点密度、路线备选数量以及缺失返程时的搜索结果。模拟轮数表示请求之间的依赖关系，不能换算成真机秒数。

应用层和接收端测试还使用 Python 3、Flask 与本地回环端口。先完成核心编译，再在已激活的 Python 虚拟环境中运行。以下示例使用 PowerShell。

```powershell
python -m pip install -r server/requirements.txt
python -B -m unittest discover -s server
foreach ($test in Get-ChildItem app/tests -Filter '*.cjs' -File) {
  node $test.FullName
  if ($LASTEXITCODE -ne 0) { throw $test.Name }
}
```

## 构建 HarmonyOS 应用

本源码快照对应 **1.0.18（1000018）**，工程使用 HarmonyOS SDK 26 和本地 HAR 模块。两个本机配置文件已被 Git 忽略。首次构建前，在仓库根目录从模板生成它们。

```powershell
if (!(Test-Path app/build-profile.json5)) {
  Copy-Item app/build-profile.template.json5 app/build-profile.json5
}
$config = 'app/entry/src/main/ets/config'
if (!(Test-Path "$config/BuildConfig.ets")) {
  Copy-Item "$config/BuildConfig.template.ets" "$config/BuildConfig.ets"
}
```

用 DevEco Studio 打开 `app`，保留它与 `planner-core` 的相对位置，完成依赖同步。模板可用于未签名构建。真机使用自己的应用标识、匹配的签名和 Map Kit 服务配置。需要调整包名时，请同时核对 AppScope 和构建配置中的对应项。

仓库不包含签名、开发者凭据、真实问卷入口或线上服务地址。反馈、隐私说明和可选计数服务的配置见 [config](app/entry/src/main/ets/config)。请勿把真实密钥或签名文件提交到仓库。这里提供源码，不分发安装包或测试资格。

## 许可证

本项目的原创代码和文档采用 [MIT + No Capture License 1.1](LICENSE)（`LicenseRef-MITNC-1.1`）。未被条款排除的使用者可按许可证使用、修改、分发和商用。具体排除条件见许可证第 2 节。第三方依赖、SDK 和地图服务各自遵循原有许可及服务条款。

[许可证上游与版本说明](https://github.com/the-shop/mitnc/tree/v1.1)

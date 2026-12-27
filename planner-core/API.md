# 整趟接驳规划契约

## 1. 入口与数据流

```ts
planJourney(input: JourneyInput, port: JourneyDataPort,
  options?: PlanningOptions): Promise<PlannedJourney>

confirmPlanParking(journey: PlannedJourney, selectedPlanId: string): JourneyInput

beginJourney(journey: PlannedJourney, selectedPlanId: string): JourneyExecution
currentInstruction(progress: JourneyExecution): JourneyInstruction | undefined
completeCurrentInstruction(progress: JourneyExecution): JourneyExecution

discoverCandidates(input: JourneyInput, port: JourneyDataPort,
  policy?: CandidatePolicy): Promise<CandidateSet>

JourneyPlanner.plan(input: JourneyInput, candidates: CandidateSet,
  port: JourneyDataPort, policy: SearchPolicy): Promise<JourneyResult>

normalizeHuaweiTransitRoute(raw: HuaweiTransitRoute, request: RouteRequest,
  queriedAtSec: number, resolve: TransitPointResolver): RouteQuote

expandJourney(plan: JourneyPlan): JourneyInstruction[]
```

应用使用planJourney统一入口；底层函数仍可独立调用。服务不导入系统定位、页面或存储；精确字段以src/contracts.ts、JourneyService.ts和JourneyExecution.ts为准。

PlannedJourney包含version=2、不可变input、candidates、result、presentations、queries与audit。audit独立重放全部结果，未通过者不进入plans/representatives。presentations含canStart、具体步骤、方案出发方式、同口径指标及对条件齐备参考方案的差值，未知为null。没有条件齐备参考方案时不编造差值。

应用通过 `PlanningOptions.onFirstReady` 接收至多一条可提前开始的完整往返。1.0.18 的单车新行程可提前给出电瓶车直骑或地铁接驳、汽车不动的公交往返、完整直驾，或汽车须移动时的站旁接驳。`onComparisonReady` 在另一类也通过独立重放时至多调用一次，第一张沿用首条的 ID 和操作步骤，第二张为不同类别。两份快照均带 `preview: true`，支持 `beginJourney`。仅用同一轮查询缓存、车辆状态和预算。返回顺序由规划器决定，应用无需等待回调完成。没有合格提前结果时直接交付终版。

双车沿用原有接驳预览规则。随身电瓶车需要归位且汽车已在归处时，车站及站口确定即可查电瓶车接驳，汽车停车场同时查找。终版排名仍可变化。已查看路线未入选终版时，调用方需保留实际展示的快照和选中项，避免按新列表位置误启动其他方案。

回调接收独立的可序列化快照，应用修改快照或回调报错均不影响后台搜索。`planJourney` 的 Promise 给出全量比较后的最终结果。输入变更、用户开始行程等情形可通过可选的 `PlanningOptions.isCancelled` 终止旧规划，并向华为端口构造函数第三个参数传入相同函数以取消排队中的 SDK 请求。已发到 SDK 的调用可以收尾，应用须按本次运行身份接收结果。

confirmPlanParking 只确认所选方案实际使用且需要确认的车型与具体点 ID，返回新输入供重算。beginJourney 接受通过审查且为 ready 的方案。新规划使用路边参考点的电瓶车可直接开始。completeCurrentInstruction 只在用户明确完成步骤时生成快照。快照可 JSON 保存与恢复，打开地图或返回应用均保留当前步骤。

## 2. 输入快照

`JourneyInput`：

| 字段 | 规则 |
| --- | --- |
| origin / errand / personGoal | 实际 O/D/E。仅算已办余程时 errand 沿用 origin 作兼容占位，不产生办事动作或办事点查询 |
| resuming / startPhase | 新行程至少有一辆参与车。恢复时传 resuming=true，已归位的车可全部退出计算。已办事时传 startPhase='return'，直接从实况起算，使用 outboundDepartureSec 表示本次出发下界。若人车已全部到位，步骤为空、canStart=false，由本人核对收尾 |
| points | 含每车 current/goal 引用的地点；坐标统一为 GCJ-02 |
| vehicles | 至多两辆参与车；id、kind、currentPointId、goalPointId；没有 primaryVehicleId，出发方式由方案产生 |
| knownParking | 用户已知位置及支持车型；不能把地图 POI 自动标为用户确认 |
| outboundDepartureSec | 可选去程时刻；未知时不承诺班次 |
| returnDepartureSec | 可选的返程出发时刻。未填写时按去程最早可到达办事点的时刻查询，办完后须核对实际班次。没有绝对出发时刻可用时保留未指定查询 |
| pickupBufferSec / parkBufferSec | 可选实际配置；未给时保持未知，不补虚假耗时 |

输入不被修改；本模块不保存长期档案、不记录用户坐标日志、不回写车辆实际位置。

## 3. 真实数据端口

```ts
interface JourneyDataPort {
  readonly providerId: string;
  routes(request: RouteRequest): Promise<RouteQuote[]>;
  stationsNear(point: Point, radiusM: number, limit: number): Promise<Station[]>;
  parkingNear(point: Point, kind: VehicleKind,
    radiusM: number, limit: number): Promise<ParkingPoint[]>;
}
```

### routes

- 输入：mode=walk/transit/drive/cycling，from/to，outbound/return 阶段，可选出发时刻；公共交通可指定 recommended/subway 偏好。
- 从已知出发时刻逐段累积行进和已知取停车估时。取停车、路段或办事耗时未知时，后续公交和驾车查询可以使用已知的最早出发时刻。该路段的 `TravelAction.earliestDepartureOnly` 为 `true` 时，`quote.departureTimeSec` 是本次向供应商查询的下界。页面可据此提示时刻不确定，独立重放会核对该下界。旧快照可不含此标记。车站发现阶段的公交查询只用于召回站点，最终方案另按本条行程的时间条件核验。
- 华为适配器记录实际传给 SDK 的查询时刻。若已知地图按早于所需出发时间的条件返回估计，该段被排除。当前适配器没有核验逐班发车和实际运营的末班时间。
- 输出：多条有序路线候选，保留完整 `sections`。公交必须含必要起始步行、乘车和末段步行；不是只有两个端点和总分钟数。
- `RouteQuote.durationSec` 是整条父级时间，只计一次；子段不重复相加。`walkingM` 是父级公共交通内已包含的全部步行；最长连续步行从明确分段计算。
- `detailComplete=false` 或分段不连通时，不进入完整方案；记录 `DataGap`。
- 时间、距离缺失为 `null`。不把 null 作为0，也不认为两个未知值相等而剪枝。
- 电瓶车请求的是原始 cycling 路线；核心按单次移动时长×0.6，不能把旧适配器已经乘过的 ebike 时长再次传入。
- SessionDataPort按规范化端点、方式、阶段、出发时刻和公交偏好缓存，同次行程复用，新行程重新查询。queries的routes/stations/parking是去除缓存后的逻辑请求；华为端口的requestCount与结果queries.providerCalls另列实际SDK调用量，地点查询可能含多个关键词，不能混称一个调用。

### stationsNear

- 返回站点和已知出入口。同一站 ID 在候选发现时合并该站的不同出入口。`Station.mode` 可选，来自公交路线或附近站查询类型。`outboundBoarding` 在某条 O→D 公交路线从该站首乘时置为 true。
- 初始站点范围3公里、每锚点4站、合并上限20站；分来源轮流保留，不按一个长列表全局截断。
- 这是候选发现范围，不证明在该站上车一定更快；最终用实际公共交通行程决定。

### parkingNear

- 规划器仅对汽车调用 `parkingNear`。华为端口兼容原车型参数，对 `ebike` 直接返回空数组，对 `car` 查询“停车场”。汽车设施须有实际坐标，默认站旁查询半径 500 米、每站最多 2 点，D 附近查询半径 1000 米、最多 3 点。缺设施时记录相应汽车分支缺口。
- 电瓶车候选在本机由站口坐标、缺入口时的车站坐标和 D 坐标派生。每个站最多取两个不同入口。临停参考保留原地点 ID、坐标、车站关联，permission 为 `{kind:'ebike', confirmed:false, evidence:'ebike-roadside'}`。去程停车和返程取车使用同一地点、同一辆车。用户现场选择允许停放处。
- `canPlanParking(permission)` 对已确认条件及电瓶车路边参考放行。未确认的已知电瓶车常停点在新规划时也可用作参考。汽车设施证据 `provider-car` 只表明该点有汽车设施，待确认的汽车候选仍保留 claims。
- 显式确认作用于具体车型与停车点 ID，确认后重算时保留点与车站的关联。旧已保存方案沿用当时的步骤和确认记录。

## 4. 华为数据映射

依据本机SDK26 `@hms.core.map.navi.d.ts` 的公开结构，`HuaweiTransitNormalizer.ts` 已实现以下转换并通过本机响应形状检查；真实服务响应已在公开地点正常流程中接入验证，未做地图准确性测量：

| 华为字段 | V2用途 |
| --- | --- |
| TransitRoute.sections[].pedestrianSection | 步行起终点、距离、时长 |
| transitSection.departure.place / arrival.place | 上下车站点与坐标 |
| transitSection.transport.name / mode / headsign | 线路、公交/地铁及方向 |
| departure.entrance / arrival.exit | 可选入口/出口，不编造缺失值 |
| intermediateStops | 可选经停数量 |
| travelSummary.duration / length | 子段展示，不能另加到父级总时间上 |
| busSortInfo.totalCost | 父级总秒数；缺失保持未知，不以可能不含等候的子段之和冒充 |
| busSortInfo.walkLength / transferNum | 总步行与换乘；无汇总时从有明确结构的分段计算 |
| TransitRouteParams.preference=0 / 1 | 推荐/地铁优先；种子发现及站点接驳种子分别查询，调用次数计入预算 |

`TransitPointResolver` 由适配层提供应用内稳定地点身份；公交坐标点不是伪造的华为POI ID。必要站名/线路或步行衔接缺失会导致 `detailComplete=false`。入口可缺失，但不能显示不存在的几号口。

HuaweiJourneyDataPort 负责车站与汽车停车 POI 搜索、四种出行路线、调度及实际调用计数。HuaweiRoadNormalizer 保留实际路段端点、距离和原始秒数。harmony/HuaweiSdkGateway.ets 将契约绑定到真实 navi/site 方法。

地点查询轮流保留“地铁站”和“公交站”检索结果。汽车另查“停车场”，仅保留有名称、坐标且在范围内的设施。电瓶车使用上述临停参考，公交、步行和骑行路段仍须通过完整性核对。

独立请求最多同时进行 4 个，其中地点搜索同一时刻最多 1 个。实际限制每秒调用量或服务繁忙时退避一次，随后串行。每次规划的逻辑预算仍为路线 180、附近搜索 110，核心的 160/64 请求预算继续生效。候选发现和搜索按原逻辑顺序登记及合并结果，优先完成随身车辆接驳。步行与骑行可复用本次相同参数的完整成功响应，公交仅合并同时进行的同阶段、同端点、同偏好、同出发时间查询。重算开启新的会话。实际 SDK 调用 `providerCalls` 与逻辑路线请求分别统计。

## 5. 求解结果

`JourneyResult`：

- `plans`：已经到达全人车终态的完整候选；包含实际行动链、每车最终位置、完整路线明细和时间口径。
- `representatives` 最多三个，按整趟时间、步行及换乘/取停车选出有差异的走法。在双车场景中，如果有已放行、未被同条件其他方案支配的直接电瓶车接驳，为它保留一个展示席位。该走法从身边取电瓶车，乘车办事后回同一点取同一辆车，其余车辆留在原处。若原首选需要切换自有车，直接接驳优先显示。
- `comparisonTimeBasis`：全部完整候选的行进和取停车耗时已知时为travelWithEvents，否则为travelOnly。全部候选使用同一比较口径，办事耗时始终不计入。
- `gaps`：站点、停车位置、路线明细、时间冲突、内部完整性审查失败或预算缺口。路线缺口包含fromPointId/toPointId、phase、mode和可选departureTimeSec，明确哪段数据影响判断。
- `seedCoverage`：每辆车、每个站旁停车点的往返取车种子结果；completePlans为本种子生成的完整候选数，continuations为需继续收尾数，truncated表示组合或请求被截断。不是宣称该站所有走法都已搜索完。
- `routeQueries / expansions / truncated`：本次核心搜索的调用与搜索覆盖。候选发现调用单独发生，不能把此计数误称全部API调用量。

`JourneyPlan.initialState` 和 `actionStates` 保存初始及每个高层动作后的phase、人和各车辆位置；actionIndex对应actions的索引。它们是计划状态，不等于用户已经执行，不能直接写回车辆实际位置。

`JourneyPlan.status` 为 `ready` 或 `needsParkingConfirmation`。路线缺段的分支不会作为完整计划混入其中。停车待确认与时间估计条件必须展示给用户。

`JourneyAction` 仅三组：移动、取/停车、办事。公共交通移动保留全分段，由 `expandJourney()` 生成步行、上车、乘车、下车等实际步骤；所有展开步骤都是 `detail-only`，指标仍由父级计算。

人车状态同址判断使用8米应用容差，不改用户原始点，也不生成伪零值地图路段；此容差不用于传播停车确认。

华为路线端点的路网匹配另行记录endpointMatches：requested、matched、offsetM、side和source。适配层只接受100米以内的端点匹配（应用初始规则，并非官方精度承诺）；保留实际道路/入口坐标及原始指标，直线偏移不伪造为步行路段或额外时长。公共交通内部段间连接仍使用原规则，大于匹配范围或内部不连通则报告缺口。此规则不扩大停车确认范围，也不允许在另一个停车点取车。终态保存实际位置引用，不强行改写成计划终点记录。

## 6. 搜索预算与可解释性

`INITIAL_SEARCH_POLICY` 是当前默认配置：总算路160次、接驳种子64次、展开2000个标签、接收3000个标签、路径最多32个动作/8次车辆移动、每次最多3个路线候选、每车4个接驳种子、每个种子阶段最多12条组合（maxSeedPrefixes）。达到组合上限按多个指标轮流保留，标为截断，不把局部最快当作完整最优。

预算限定搜索工作量，超限保留 `truncated`。当人在一辆待归位车旁且其他车均已归位时，优先试这辆车的多个往返接驳。选点保留用户明确确认的停车位置，电瓶车兼顾实际去程首乘站、地铁及附近不同站。剩余预算还用于其他车辆、同站其他停放点与通用搜索。到唯一办事点就进入办事阶段。无中间个人移动、办事或换车时，连续用车视为同一段。

不按学校、健身房等名称分支。不默认指定出发车。不把较少骑行距离当成收益。不把未确认停车和未知班次当作确定条件。已知到达时间晚于指定返程时间时，该分支不能通过；到达时间未知时保留时间不确定性说明。

## 7. 原生应用接入

原生工程通过本地 HAR 引用同一份 TypeScript 核心。应用的 JourneyServiceV2 负责输入、地图服务、停车确认、取消、重算和执行快照。打开外部地图不会推进步骤。车辆在新行程中预填默认停放点，不根据完成或提前结束自动改写长期停放设置。最近比较和执行进度保存在本机。规划器只提供有限候选，现场停车条件和班次仍需核对。

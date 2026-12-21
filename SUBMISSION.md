# Speed Demon II: Golden Gate Grand Prix — 参赛准备稿
官网 https://speeddemon.dev/2027/online-hackathon/ （2026-12-21核实）
- 时间：2027-01-29 15:00 UTC kickoff，练习日后48h race 01-30 15:00至02-01 15:00 UTC（北京时间02-01 23:00截止）；赛道规格与最终规则2027-01-27公布
- 奖金：$2,000现金（1st $700/2nd $300/3rd $150，最快圈/领跑/逆袭/Underdog各$100，class/sector/judges各$50多项）；Wise/Payoneer/银行电汇USD，PayPal可收款地区可选
- 其他奖励：每队partner credits/plans/licences（官网称总额随队数增长）
- 资格：18+全球线上免费，1-4人；AI agent explicitly allowed，无披露要求（.speed-demon.yaml命名agent）
- 形式：GitHub仓装只读Speed Demon App，四赛道慢语言优化，每push自动计时；无视频/绑卡/手机号
## 预制作品（Neon最高档）
四赛道四语言（Grand Chelem +10%速度加成）：Ingest=Perl计数排序直方图分位数；Index=Lua5.4位打包位置倒排+galloping交集；Join=mawk双路径RFC4180解析+哈希join；Traverse=Ruby CSR+Dijkstra二叉堆。tools/gen.py合成数据+Python参考校验；index.html离线演示+浏览器内mini benchmark+倒计时。
验收：ingest/join与Python参考逐字节一致（full scale ingest 310k行623ms，join mawk 1.52s）；lua/ruby本机未装，静态审查，待装运行时后跑gen.py --verify。
## 待办（主agent）
1. 官网注册车队（免费）+给本仓装只读GitHub App
2. 2027-01-27规格公布后按真实输入/输出格式适配四赛道，装lua5.4/ruby验证
3. 01-29练习日+01-30至02-01 race期间持续push优化（agent全程可跑）
4. 获奖后选Payoneer/电汇收款（大陆可行性获奖时确认）
## 概率/期望（粗估）
Part I 144队；现金位约17个但单队限1 podium+1其他奖。预制+48h agent持续优化，拿任一现金奖约8-12%，期望约$40-70；大概率只拿partner credits。

require 'yaml'

ROOT = File.expand_path('..', __dir__)

def check(condition, message)
  raise message unless condition
end

def entries(name)
  File.readlines(File.join(ROOT, name), encoding: 'UTF-8').map(&:strip).reject { |s| s.empty? || s.start_with?('#') }
end

template = YAML.load_file(File.join(ROOT, 'config-template.yml'))
groups = template.fetch('proxy-groups').map { |g| [g.fetch('name'), g] }.to_h
builtins = %w[DIRECT REJECT REJECT-DROP]
business_options = {
  '默认代理' => %w[默认自动 默认手动],
  '开发交互' => %w[亚洲自动 开发手动],
  '谷歌服务' => %w[默认代理 谷歌手动],
  'AI平台' => %w[AI自动 AI手动],
  '微软服务' => %w[默认代理 微软手动],
  '国际社交' => %w[默认代理 社交手动],
  '中间地带' => %w[默认代理 社区手动],
  '文件下载' => %w[默认自动 下载手动]
}
business = business_options.keys
personal_groups = ['个人组网']
manual_groups = %w[默认手动 AI手动 开发手动 下载手动 谷歌手动 微软手动 社交手动 社区手动]
regions = %w[美国节点 香港节点 亚洲自动 日本节点 台湾节点 新加坡组 其他地区]
auto_pools = %w[AI自动 优质自动 AI优选 优质优选 AI备用 优质备用 默认自动 流量自动]
chain_groups = %w[中转服务 落地服务 家宽手动]
expected_groups = business + personal_groups + auto_pools + ['自建自动'] + regions + manual_groups + chain_groups
check(template.fetch('proxy-groups').map { |g| g.fetch('name') } == expected_groups, 'Unexpected or duplicate groups')
visible_groups = business + personal_groups + regions + manual_groups + chain_groups
hidden_groups = expected_groups - visible_groups
check(groups.values.reject { |g| g['hidden'] }.map { |g| g['name'] } == visible_groups, 'Unexpected dashboard groups')
check(groups.values.none? { |g| g['include-all'] }, 'Unrestricted node inclusion')

personal_pool_name = '个人组网节点池'
personal_node_name = 'EasyTier-本地'
personal_pool = template.fetch('proxy-providers').fetch(personal_pool_name)
check(personal_pool == {'type' => 'inline', 'payload' => [
  {'name' => personal_node_name, 'type' => 'socks5', 'server' => '127.0.0.1', 'port' => 12808, 'udp' => false}
]}, 'Personal network must use the local EasyTier SOCKS5 port')
personal_group = groups.fetch('个人组网')
check(personal_group['type'] == 'select' && personal_group['proxies'] == ['DIRECT'] && personal_group['use'] == [personal_pool_name], 'Personal network must default to DIRECT with EasyTier as its only other option')
check(!personal_group['include-all-proxies'] && !personal_group['include-all-providers'], 'Unrelated nodes leaked into personal networking')
groups.each do |name, group|
  next if name == '个人组网'
  collects_personal_pool = group['include-all-providers'] || (group['use'] || []).include?(personal_pool_name)
  next unless collects_personal_pool
  included = !group['filter'] || Regexp.new(group['filter']).match?(personal_node_name)
  excluded = group['exclude-filter'] && Regexp.new(group['exclude-filter']).match?(personal_node_name)
  check(!included || excluded, "Local EasyTier node leaked into #{name}")
end

connectivity_probe = ['https://cp.cloudflare.com', 204]
provider_probe = template.fetch('PProviders').fetch('health-check')
check(provider_probe.values_at('url', 'expected-status') == connectivity_probe, 'Provider must use the common connectivity probe')
tests = {
  'AI自动' => ['https://api.openai.com/v1/models', 401],
  '优质自动' => ['https://github.com/robots.txt', 200],
  'AI优选' => ['https://api.openai.com/v1/models', 401],
  '优质优选' => ['https://github.com/robots.txt', 200],
  'AI备用' => ['https://api.openai.com/v1/models', 401],
  '优质备用' => ['https://github.com/robots.txt', 200]
}
(regions + %w[默认自动 流量自动 自建自动]).each { |name| tests[name] = connectivity_probe }
check(groups.values.select { |g| g['type'] != 'select' }.map { |g| g['name'] }.sort == tests.keys.sort, 'Unexpected automatic groups')
tests.each do |name, (url, status)|
  g = groups.fetch(name)
  failover = %w[AI自动 优质自动].include?(name)
  check(g['type'] == (failover ? 'fallback' : 'url-test') && g['url'] == url && g['expected-status'] == status, "Invalid health check: #{name}")
  check(g['hidden'] == hidden_groups.include?(name) && (failover || !g['proxies']), "Invalid automatic group visibility or node candidates: #{name}")
  check(g['empty-fallback'] == 'REJECT', "Empty automatic pool must reject: #{name}")
  active = %w[AI自动 优质自动 AI优选 优质优选 AI备用 优质备用].include?(name)
  check(g['interval'] == (active ? 60 : 300) && g['lazy'] == !active, "Unexpected health-check scheduling: #{name}")
end
groups.each do |name, g|
  check(g['icon'].to_s.start_with?('https://github.com/Koolson/Qure/raw/master/IconSet/Color/'), "Missing group icon: #{name}")
end
%w[AI优选 优质优选].each do |name|
  g = groups[name]
  check(g['include-all-proxies'] && g['include-all-providers'] && !g['use'] && !g['proxies'] && g['filter'] == '优质', "Quality markers not collected: #{name}")
  check(Regexp.new(g['exclude-filter']).match?('流量 美国 01'), "Traffic node leaked into quality candidates: #{name}")
  %w[[优质]家宽落地美国01 [优质]美西DMIT美国01].each { |n| check(Regexp.new(g['filter']).match?(n) && !Regexp.new(g['exclude-filter']).match?(n), "Quality node rejected: #{n}") }
end
{'AI自动' => %w[AI优选 AI备用], '优质自动' => %w[优质优选 优质备用]}.each do |name, pools|
  g = groups.fetch(name)
  check(g['proxies'] == pools, "Failover must use preferred then backup pools: #{name}")
  check(!g['include-all-proxies'] && !g['include-all-providers'] && !g['use'] && !g['filter'] && !g['exclude-filter'], "Failover must not collect individual nodes: #{name}")
  pools.each { |pool| check(g.values_at('url', 'expected-status') == groups[pool].values_at('url', 'expected-status'), "Pool/failover probes differ: #{pool}") }
end
%w[AI备用 优质备用].each do |name|
  g = groups.fetch(name)
  check(g['include-all-proxies'] && g['include-all-providers'] && !g['use'] && !g['proxies'], "Backup omits ordinary nodes: #{name}")
  check(g['tolerance'] == 50, "Backup selection or tolerance changed: #{name}")
  ['普通 美国 01', '普通 日本 01'].each { |n| check(Regexp.new(g['filter']).match?(n) && !Regexp.new(g['exclude-filter']).match?(n), "Ordinary backup rejected: #{name}") }
  ['[优质] 美国 01', '流量 美国 01', '免费 美国 01', 'Free 美国 01', '未配置', '剩余100GB', '重置提示'].each { |n| check(Regexp.new(g['exclude-filter']).match?(n), "Invalid backup accepted: #{name}") }
end
manual_extras = {
  '默认手动' => %w[AI自动 自建自动],
  '开发手动' => %w[优质自动 自建自动],
  '下载手动' => %w[流量自动 自建自动],
  '谷歌手动' => %w[自建自动 流量自动],
  '微软手动' => %w[自建自动 流量自动],
  '社交手动' => %w[自建自动 流量自动],
  '社区手动' => %w[自建自动 流量自动]
}
business_options.each do |name, (default, manual_name)|
  entry = groups.fetch(name)
  shared_exits = %w[默认代理 默认自动] - [name]
  expected_options = ([default, manual_name] + shared_exits + regions + chain_groups + ['DIRECT']).uniq
  check(entry['type'] == 'select' && entry['proxies'] == expected_options, "Business option order: #{name}")
  check(!entry['include-all-proxies'] && !entry['include-all-providers'] && !entry['use'], "Individual nodes listed in #{name}")

  manual = groups.fetch(manual_name)
  manual_options = ([default] + shared_exits + regions + manual_extras.fetch(manual_name, []) + chain_groups + ['DIRECT']).uniq
  check(manual['type'] == 'select' && manual['proxies'] == manual_options, "Manual option order: #{manual_name}")
  check(manual['include-all-proxies'] && manual['include-all-providers'], "Manual nodes missing: #{manual_name}")
  include_pattern = Regexp.new(manual.fetch('filter'))
  exclude_pattern = Regexp.new(manual.fetch('exclude-filter'))
  check(include_pattern.match?('普通 香港 01') && !exclude_pattern.match?('普通 香港 01'), "Ordinary node unavailable in #{manual_name}")
  check(exclude_pattern.match?('剩余100GB') && exclude_pattern.match?('流量节点池未配置'), "Subscription metadata exposed in #{manual_name}")
end
ai_group = groups.fetch('AI手动')
ai_filter = Regexp.new(ai_group.fetch('filter'))
ai_exclude = Regexp.new(ai_group.fetch('exclude-filter'))
['普通 香港 01', '普通 日本 01', '[优质] 美国 01'].each do |name|
  check(ai_filter.match?(name) && !ai_exclude.match?(name), "AI manual selection hides #{name}")
end
['流量 美国 01', '免费 日本 01', 'Free 韩国 01', '剩余100GB'].each do |name|
  check(ai_exclude.match?(name), "AI manual selection includes #{name}")
end
%w[流量自动].each do |name|
  g = groups[name]
  check(!g['use'] && !g['proxies'] && g['include-all-proxies'] && g['include-all-providers'], "Traffic collection misses flattened or mixed subscriptions: #{name}")
  check(g['filter'] == '流量', "Traffic collection must require the name marker: #{name}")
  %w[流量香港01 低倍率流量美国01].each { |n| check(Regexp.new(g['filter']).match?(n) && !Regexp.new(g['exclude-filter']).match?(n), "Traffic node rejected: #{n}") }
  %w[剩余流量100GB 流量节点池未配置].each { |n| check(Regexp.new(g['exclude-filter']).match?(n), "Traffic metadata accepted: #{n}") }
  check(g['empty-fallback'] == 'REJECT', "Traffic pool must not fall back to DIRECT: #{name}")
end
provider_filter = Regexp.new(template.fetch('PProviders').fetch('filter'))
check(provider_filter.match?('流量 香港 01'), 'Subscription loader removes traffic nodes before grouping')
check(!provider_filter.match?('剩余流量 100GB'), 'Subscription loader accepts quota metadata')
landing = groups.fetch('落地服务')
check(landing['type'] == 'select' && landing['empty-fallback'] == 'REJECT', 'Landing must allow manual selection and reject an empty pool')
check(landing['include-all-proxies'] && landing['include-all-providers'] && !landing['use'] && !landing['proxies'], 'Landing pool misses flattened or provider nodes')
landing_pool = template.fetch('proxy-providers').fetch('落地节点池')
check(landing_pool['override'] == {'additional-prefix' => '[落地] '}, 'Dedicated landing provider marks nodes with unrecognized names')
relay_landing_pool = template.fetch('proxy-providers').fetch('接力落地节点池')
check(relay_landing_pool['override'] == {'additional-prefix' => '[接力] ', 'dialer-proxy' => '中转服务'}, 'Chained landing provider must use the relay selector')
landing_filter = Regexp.new(landing.fetch('filter'))
landing_exclude = Regexp.new(landing.fetch('exclude-filter'))
residential_nodes = ['防失联 日本 01 fiber', '防失联 美国 01 auto', '防失联 06 RU-slow', '防失联 02 Allowlist Only', '【防失聯】日本01']
landing_nodes = %w[
  美国落地01 Family日本01 fAMILY日本02 住宅香港01 家宽台湾01 家寬香港01
  家庭宽带新加坡01 家用寬帶新加坡02 Residential美国01 Landing美国01 接力日本01
  末跳美国01 最終出口美国01 鏈路出口英国01 Home-IP美国01 Home_Broadband美国01 Last-Hop美国01
] + residential_nodes + ['Final Exit 日本01'] + [landing_pool, relay_landing_pool].map do |pool|
  pool.fetch('override').fetch('additional-prefix') + 'JP-Generic-01'
end
landing_nodes.each do |name|
  check(landing_filter.match?(name) && !landing_exclude.match?(name), "Landing node rejected: #{name}")
end
residential = groups.fetch('家宽手动')
check(residential['type'] == 'select' && residential['include-all-proxies'] && residential['include-all-providers'] &&
      !residential['proxies'] && residential['empty-fallback'] == 'REJECT', 'Residential group must manually select available residential nodes')
residential_filter = Regexp.new(residential.fetch('filter'))
residential_exclude = Regexp.new(residential.fetch('exclude-filter'))
(residential_nodes + ['家宽 美国 01', '[家宽] 美国落地1', '[接力] 家宽 美国 01', '素心 美国 17 [住宅]', 'Family日本01']).each do |name|
  check(residential_filter.match?(name) && !residential_exclude.match?(name), "Residential node rejected: #{name}")
end
%w[美国落地01 中转美国01 流量家宽香港01 家宽订阅未配置].each do |name|
  check(!residential_filter.match?(name) || residential_exclude.match?(name), "Unrelated node in residential selection: #{name}")
end
%w[普通美国01 原生美国01 中转美国01 IPLC美国01 流量Family香港01 住宅订阅未配置 剩余家宽流量].each do |name|
  check(!landing_filter.match?(name) || landing_exclude.match?(name), "Unexpected landing node accepted: #{name}")
end
(regions + %w[自建自动 默认自动 中转服务]).each do |name|
  group = groups.fetch(name)
  exclude = Regexp.new(group.fetch('exclude-filter'))
  check(group.fetch('exclude-filter').start_with?(landing.fetch('filter') + '|'), "Landing tags differ in #{name}")
  check(group['use'] == ['默认节点池'] && exclude.match?('流量美国01'), "Main pool isolation: #{name}")
  landing_nodes.each do |node|
    check(exclude.match?(node), "Landing node #{node} available as upstream in #{name}")
  end
  check(!exclude.match?('普通美国01'), "Ordinary node rejected by #{name}")
end
relay_options = (['亚洲自动'] + regions + %w[自建自动 默认自动 DIRECT]).uniq
check(groups['中转服务']['proxies'] == relay_options, 'Relay must default to Asia and allow direct dialing')
%w[AI备用 优质备用].each do |name|
  exclude = Regexp.new(groups.fetch(name).fetch('exclude-filter'))
  residential_nodes.each do |node|
    check(exclude.match?(node), "Residential subscription node #{node} enters #{name} without opt-in")
  end
end
named_regions = %w[香港节点 日本节点 台湾节点 新加坡组 美国节点]
filters = named_regions.map { |name| groups.fetch(name).fetch('filter').sub(/\A\(\?i\)/, '') }
check(groups['其他地区']['filter'] == '(?i)^(?!.*(?:' + filters.join('|') + '))', 'Other must complement named regions')

visit = lambda do |name, stack|
  check(!stack.include?(name), "Group reference cycle: #{(stack + [name]).join(' -> ')}")
  (groups[name]['proxies'] || []).each do |child|
    check(groups.key?(child) || builtins.include?(child), "Missing group: #{child}")
    visit.call(child, stack + [name]) if groups.key?(child)
  end
end
groups.each_key { |name| visit.call(name, []) }

rules = template.fetch('rules')
providers = template.fetch('rule-providers')
rules.each do |r|
  parts = r.split(',')
  check(providers.key?(parts[1]), "Missing rule provider: #{parts[1]}") if parts[0] == 'RULE-SET'
  target = parts[-1] == 'no-resolve' ? parts[-2] : parts[-1]
  check(groups.key?(target) || builtins.include?(target), "Missing rule target: #{target}")
end
order = %w[aaa_block aaa_ads category-public-tracker private_domain private_ip lan aaa_direct aaa_community aaa_direct_process aaa_ai aaa_traffic aaa_proxy category-ai-!cn microsoft google aaa_quality ai_suite google_ip apple-cn cloudflare-cn download cn_domain geolocation-!cn cn_ip]
actual = rules.grep(/^RULE-SET,/).map { |r| r.split(',')[1] }
check(actual == order && actual.sort == providers.keys.sort, 'Rule priority or provider usage changed')
check(rules.last == 'MATCH,默认代理', 'Unexpected final policy')

personal_rules = %w[IP-CIDR,10.66.0.0/16,个人组网,no-resolve IP-CIDR,10.10.110.0/24,个人组网,no-resolve]
check(rules.select { |rule| rule.split(',').include?('个人组网') } == personal_rules, 'Unexpected personal network coverage')
personal_rules.each do |rule|
  %w[RULE-SET,private_domain,DIRECT RULE-SET,private_ip,DIRECT,no-resolve RULE-SET,lan,DIRECT,no-resolve].each do |lan_rule|
    check(rules.index(rule) < rules.index(lan_rule), "Personal network shadowed by #{lan_rule}")
  end
end

social_rules = %w[GEOSITE,telegram,国际社交 GEOIP,telegram,国际社交,no-resolve GEOSITE,twitter,国际社交]
check(rules.select { |rule| rule.split(',').include?('国际社交') } == social_rules, 'International social must only cover Telegram and Twitter')
social_rules.each do |rule|
  index = rules.index(rule)
  check(index && index > rules.index('RULE-SET,aaa_direct,DIRECT') && index < rules.index('RULE-SET,aaa_direct_process,DIRECT'), "Social routing priority: #{rule}")
end
community_rule = 'RULE-SET,aaa_community,中间地带'
check(rules.select { |rule| rule.split(',').include?('中间地带') } == [community_rule], 'Community routing must use its dedicated provider')
community_provider = providers.fetch('aaa_community')
check(community_provider.values_at('type', 'behavior', 'format') == %w[http classical text] && community_provider.fetch('url').end_with?('/community.list'), 'Unexpected community provider format or source')
community_entries = entries('community.list')
check(community_entries.all? { |rule| rule.match?(/\ADOMAIN(?:-SUFFIX)?,[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/) }, 'Community rules must be domain matches')
community_domains = %w[linux.do idcflare.com v2ex.com nodeseek.com hostloc.com]
check((community_domains.map { |domain| "DOMAIN-SUFFIX,#{domain}" } - community_entries).empty?, 'Missing core community domains')
check(community_entries.none? { |rule| rule.split(',').last.match?(/(?:\A|\.)v2ex\.co\z/) }, 'V2EX alternate domains must remain outside the community rule set')
Dir.glob(File.join(ROOT, '*.list')).each do |file|
  rows = entries(File.basename(file))
  check(rows.uniq == rows, "Duplicate rules: #{File.basename(file)}")
end
github_hosts = %w[github.com ssh.github.com api.github.com uploads.github.com]
github_routes = github_hosts.map { |host| "DOMAIN,#{host},开发交互" }
check(entries('ai.list').none? { |r| r.start_with?('DOMAIN-KEYWORD,') || github_hosts.any? { |host| r == "DOMAIN,#{host}" } }, 'Overbroad local AI rules')
vendor_order = ['RULE-SET,aaa_ai,AI平台'] + github_routes +
  %w[RULE-SET,aaa_traffic,文件下载 RULE-SET,category-ai-!cn,AI平台 GEOSITE,github,开发交互 RULE-SET,microsoft,微软服务 RULE-SET,google,谷歌服务 RULE-SET,aaa_quality,开发交互 RULE-SET,ai_suite,AI平台 RULE-SET,google_ip,谷歌服务,no-resolve]
check(rules.select { |r| vendor_order.include?(r) } == vendor_order, 'AI, GitHub, vendor or fallback routing changed')
%w[DOMAIN,js.stripe.com DOMAIN-SUFFIX,intercom.io].each do |r|
  check(entries('quality.list').include?(r), "Missing shared-service exception: #{r}")
end
check(entries('direct.list').none? { |r| %w[mirror ntp ghproxy ghfast].any? { |s| r == "DOMAIN-KEYWORD,#{s}" } }, 'Overbroad direct keyword')
%w[Bob Postman jetbrains-toolbox].each { |p| check(!entries('dicrec-process.list').include?("PROCESS-NAME,#{p}"), "Unconditional direct process: #{p}") }
downloads = entries('traffic.list')
check(downloads.all? { |r| r.start_with?('DOMAIN,') }, 'Bulk traffic must match exact download hosts')
check(github_hosts.none? { |host| downloads.include?("DOMAIN,#{host}") }, 'GitHub development hosts overlap the download list')
%w[release-assets.githubusercontent.com raw.githubusercontent.com codeload.github.com media.githubusercontent.com ghcr.io].each do |host|
  check(downloads.include?("DOMAIN,#{host}"), "Missing download host: #{host}")
end
samples = %w[香港01 JP-01 台湾01 SG-01 US-01 澳大利亚01]
exclusive_regions = named_regions + ['其他地区']
exclusive_regions.zip(samples).each do |expected, sample|
  matches = exclusive_regions.select { |name| Regexp.new(groups[name]['filter']).match?(sample) }
  check(matches == [expected], "Unexpected region for #{sample}: #{matches}")
end
%w[韩国01 KR-01 🇰🇷首尔01 德国01 FR-01 Russia01 加拿大01 澳门01].each do |sample|
  check(Regexp.new(groups['其他地区']['filter']).match?(sample), "Other regions missing #{sample}")
end
check(Regexp.new(groups['亚洲自动']['filter']).match?('韩国01'), 'Asia pool must still include Korean nodes')

text = File.read(File.join(ROOT, 'config-template.yml'))
mirror = text.gsub('https://github.com', 'https://gh-proxy.com/https://github.com').gsub('https://gh-proxy.com/https://github.com/robots.txt', 'https://github.com/robots.txt')
check(File.read(File.join(ROOT, 'config-template-mirror.yml')) == mirror, 'Mirror template is out of sync or mirrors a business probe')
template.fetch('proxy-providers').each do |name, p|
  next if name == personal_pool_name
  check(p['type'] == 'inline' && !p['url'] && p['payload'].all? { |node| node['type'] == 'reject' }, "Private subscription leaked into template: #{name}")
end
check(template.fetch('proxy-providers').keys == %w[默认节点池 优质节点池 流量节点池 落地节点池 接力落地节点池 个人组网节点池], 'Unexpected node pool names')
source_path = File.join(ROOT, 'config.yml')
if File.exist?(source_path)
  source = YAML.load_file(source_path)
  check(source.fetch('proxy-providers').fetch('默认节点池')['proxy'] == 'DIRECT', 'Main subscription bootstrap depends on itself')
  %w[proxy-groups rule-providers rules].each { |k| check(source[k] == template[k], "Source/template mismatch: #{k}") }
  check(source.fetch('proxy-providers').fetch(personal_pool_name) == personal_pool, 'Source/template personal node mismatch')
  check(source.dig('proxy-providers', '落地节点池', 'override', 'additional-prefix') == landing_pool.dig('override', 'additional-prefix'), 'Source/template landing provider prefix mismatch')
  check(source.dig('proxy-providers', '接力落地节点池', 'override') == relay_landing_pool.fetch('override'), 'Source/template chained landing settings mismatch')
end
puts "PASS: #{groups.length} groups (#{visible_groups.length} visible), #{rules.length} rules, pool isolation, Git boundaries and template synchronization"

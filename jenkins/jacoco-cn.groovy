import groovy.json.JsonOutput

def call(env, build) {
    return { Map metrics ->
        if (!metrics) {
            echo "未读取到 JaCoCo 覆盖率指标，跳过中文摘要发布"
            return
        }
        def metricDefs = [
            [key: 'line', label: '行覆盖率', hint: '源代码行是否被测试执行，是最常用的覆盖率入口'],
            [key: 'branch', label: '分支覆盖率', hint: 'if/else、switch、三元表达式等分支是否被覆盖'],
            [key: 'method', label: '方法覆盖率', hint: '方法是否至少被测试执行过一次'],
            [key: 'class', label: '类覆盖率', hint: '类是否至少有代码被测试执行过'],
            [key: 'instruction', label: '指令覆盖率', hint: '字节码指令级覆盖率，适合底层精细分析'],
            [key: 'complexity', label: '复杂度覆盖', hint: '圈复杂度相关覆盖情况，用于识别未测复杂逻辑']
        ]
        def formatPercent = { v -> String.format(Locale.ROOT, '%.2f%%', (v ?: 0) as BigDecimal) }
        def formatNumber = { v -> String.format(Locale.ROOT, '%,d', ((v ?: 0) as Number).longValue()) }
        def statusOf = { pct ->
            def v = (pct ?: 0) as BigDecimal
            if (v >= 80) return [text: '较好', css: 'good']
            if (v >= 60) return [text: '需关注', css: 'warn']
            return [text: '偏低', css: 'bad']
        }
        def rows = metricDefs.collect { item ->
            def m = metrics[item.key] ?: [covered: 0, missed: 0, total: 0, percentage: 0]
            def s = statusOf(m.percentage)
            """<tr><td><strong>${item.label}</strong><div class="hint">${item.hint}</div></td><td>${formatPercent(m.percentage)}</td><td>${formatNumber(m.covered)}</td><td>${formatNumber(m.missed)}</td><td>${formatNumber(m.total)}</td><td><span class="badge ${s.css}">${s.text}</span></td></tr>"""
        }.join('\n')
        def lm = metrics.line ?: [percentage: 0]
        def html = """<!doctype html><html lang="zh-CN"><head><meta charset="UTF-8"><title>JaCoCo 覆盖率中文摘要</title><style>body{margin:0;padding:24px;background:#0f172a;color:#e2e8f0;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}.wrap{max-width:1080px;margin:0 auto}h1{margin:0 0 8px;font-size:24px}.sub{color:#94a3b8;margin-bottom:20px;line-height:1.6}.summary{display:flex;gap:16px;flex-wrap:wrap;margin-bottom:18px}.card{border:1px solid rgba(148,163,184,.22);background:rgba(15,23,42,.72);border-radius:10px;padding:14px 16px;min-width:180px}.label{color:#94a3b8;font-size:13px}.value{margin-top:6px;font-size:26px;font-weight:800;color:#f8fafc}table{width:100%;border-collapse:collapse;border:1px solid rgba(148,163,184,.22);background:rgba(15,23,42,.72);border-radius:10px;overflow:hidden}th,td{padding:12px 14px;border-bottom:1px solid rgba(148,163,184,.16);text-align:left}th{background:rgba(30,41,59,.9);color:#cbd5e1;font-size:13px}td{font-size:14px}.hint{color:#64748b;font-size:12px;margin-top:4px;line-height:1.45}.badge{display:inline-flex;border-radius:999px;padding:3px 9px;font-size:12px;font-weight:700}.good{color:#86efac;background:rgba(16,185,129,.16);border:1px solid rgba(16,185,129,.28)}.warn{color:#fde68a;background:rgba(245,158,11,.16);border:1px solid rgba(245,158,11,.28)}.bad{color:#fecaca;background:rgba(239,68,68,.16);border:1px solid rgba(239,68,68,.28)}.footer{margin-top:16px;color:#94a3b8;font-size:13px;line-height:1.6}a{color:#93c5fd}</style></head><body><div class="wrap"><h1>JaCoCo 覆盖率中文摘要</h1><div class="sub">本页用于中文快速阅读；详细类、包、源码级明细仍以 Jenkins JaCoCo 原生报告为准。</div><div class="summary"><div class="card"><div class="label">核心指标：行覆盖率</div><div class="value">${formatPercent(lm.percentage)}</div></div><div class="card"><div class="label">构建编号</div><div class="value">#${build?.number ?: '?'}</div></div></div><table><thead><tr><th>指标</th><th>覆盖率</th><th>已覆盖</th><th>未覆盖</th><th>总数</th><th>状态</th></tr></thead><tbody>${rows}</tbody></table><div class="footer">建议：研发排查仍使用原生 JaCoCo 页面，项目汇报和日常巡检优先看本中文摘要。</div></div></body></html>"""
        sh 'mkdir -p target/jacoco-cn'
        writeFile file: 'target/jacoco-cn/index.html', text: html, encoding: 'UTF-8'
        publishHTML([allowMissing: true, alwaysLinkToLastBuild: true, keepAll: true, reportDir: 'target/jacoco-cn', reportFiles: 'index.html', reportName: 'JaCoCo 覆盖率中文摘要', reportTitles: '覆盖率中文摘要'])
    }
}

return this

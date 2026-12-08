def parseDeployableRows = { String tsv ->
    return tsv.readLines().findAll { it?.trim() }.collect { line ->
        def parts = line.split('\t', -1)
        if (parts.size() < 4 || parts.size() > 5 || !(parts[0] ==~ /[0-9]+/) ||
            !(parts[1] ==~ /[A-Za-z0-9_.\/-]+/) || parts[1].startsWith('/') || parts[1].tokenize('/').contains('..') ||
            !(parts[2] ==~ /[A-Za-z0-9_][A-Za-z0-9_.-]*/) || !(parts[3] ==~ /[A-Za-z0-9_-]+/)) {
            error 'package.sh 模块清单格式或标识无效，拒绝用于发布'
        }
        [order: parts[0], modulePath: parts[1], serviceName: parts[2], helmKey: parts[3], startupTimeout: parts.size() > 4 ? parts[4] : '60']
    }
}

def shellQuote = { String value ->
    if (value == null) return "''"
    if (value.indexOf('\u0000') >= 0) error 'Shell 参数不能包含 NUL'
    return "'" + value.replace("'", "'\"'\"'") + "'"
}

def selectDeployableRows = { List rows, String requested ->
    def tokens = requested?.trim()
        ? requested.split(',').collect { it.trim().replaceAll(/:selected$/, '') }.findAll { it }
        : []
    if (tokens.isEmpty() || tokens.any { it == 'ALL' }) return rows
    def matched = tokens.collect { token ->
        def normalizedToken = token.contains('|') ? token.split(/\|/, 2)[0].trim() : token
        def moduleToken = token.contains('|') ? token.split(/\|/, 2)[1].trim() : token
        def row = rows.find {
            it.modulePath == normalizedToken || it.serviceName == normalizedToken || it.helmKey == normalizedToken ||
            it.modulePath == moduleToken || it.serviceName == moduleToken || it.helmKey == moduleToken
        }
        if (!row) error "未找到可部署服务: ${token}。请使用 ./package.sh --list-modules --format=tsv 查看可选项。"
        row.serviceName
    }
    // unique(Closure) 会把 CPS 闭包交给原生 Groovy，使用显式循环保持顺序和兼容性。
    def selected = []
    def seen = []
    for (row in rows) {
        if (matched.contains(row.serviceName) && !seen.contains(row.serviceName)) {
            selected.add(row)
            seen.add(row.serviceName)
        }
    }
    return selected
}

def rowsToTsv = { List rows ->
    return rows.collect { "${it.order}\t${it.modulePath}\t${it.serviceName}\t${it.helmKey}" }.join('\n')
}

def disabledHelmServiceArgs = { List rows ->
    return rows.collect { "--set services.${it.helmKey}.enabled=false" }.join(" \\\n                                        ")
}

def normalizeTriggerName = { String value ->
    if (!value?.trim() || value == 'null') return null
    return value.trim()
}

def resolveBuildTriggerName = {
    def causes = currentBuild.getBuildCauses()
    def isManual = causes.any { cause -> cause._class?.contains('UserIdCause') }
    def buildUser = normalizeTriggerName(env.BUILD_USER) ?: normalizeTriggerName(env.BUILD_USER_ID)
    if (isManual && buildUser) return buildUser
    def userCause = causes.find { cause -> cause._class?.contains('UserIdCause') }
    def userName = normalizeTriggerName(userCause?.userName?.toString()) ?: normalizeTriggerName(userCause?.userId?.toString())
    if (isManual && userName) return userName
    def gitAuthor = normalizeTriggerName(env.GIT_COMMIT_AUTHOR)
    if (gitAuthor) return gitAuthor
    def causeClasses = causes.collect { cause -> cause._class ?: '' }
    if (causeClasses.any { it.contains('TimerTriggerCause') }) return '定时触发'
    if (causeClasses.any { it.contains('SCMTriggerCause') }) return 'SCM变更'
    if (causeClasses.any { it.toLowerCase().contains('generic') || it.toLowerCase().contains('gitea') }) return 'Webhook'
    def description = causes.collect { cause -> cause.shortDescription ?: cause.description ?: '' }.find { text -> text?.trim() }
    def descriptionLower = description?.toLowerCase()
    if (descriptionLower?.contains('started by user')) return description.replaceFirst(/^Started by user\s+/, '').trim()
    if (descriptionLower?.contains('started by timer')) return '定时触发'
    if (descriptionLower?.contains('scm change')) return 'SCM变更'
    return normalizeTriggerName(description) ?: '系统触发'
}

def updateBuildDescription = { String services = '' ->
    def parts = [
        "触发者:${env.BUILD_TRIGGER_NAME ?: '系统触发'}",
        "环境:${params.profile ?: '-'}"
    ]
    if (services?.trim()) parts << "服务:${services}"
    if (env.GIT_COMMIT_SUMMARY?.trim()) parts << "提交:${env.GIT_COMMIT_SUMMARY}"
    currentBuild.description = parts.join(', ')
}

def releaseName = { row ->
    def release = (env.CI_HELM_RELEASE_PREFIX?.trim() ?: '') + row.serviceName
    if (release.length() > 53 || !(release ==~ /[a-z0-9]([-a-z0-9]*[a-z0-9])?/)) error 'Helm release 名称无效'
    return release
}

def executeK8sRollback = { profile, clustersString, actionText = '回滚', completedOnly = false ->
    if (!(profile ==~ /[a-z0-9]([-a-z0-9]*[a-z0-9])?/) || profile.size() > 63) error 'K8s namespace 无效'
    def selRows = parseDeployableRows(readFile('.jenkins-selected-services.tsv'))
    selRows.each { releaseName(it) }
    def clusters = clustersString.tokenize(',').findAll { !it.contains(':disabled') }.collect { it.replaceAll(/:selected$/, '').trim() }.unique()
    if (clusters.any { !(it ==~ /[A-Za-z0-9_.-]+/) }) error '集群标识无效'
    def completed = []
    if (completedOnly && fileExists('.jenkins-helm-completed.tsv')) {
        completed = readFile('.jenkins-helm-completed.tsv').readLines().collect { it.split('\t', -1) }
    }
    for (cluster in clusters.reverse()) {
        def clusterName = cluster.replaceAll(/:selected/, '')
        withCredentials([file(credentialsId: "kubeconfig-${clusterName}", variable: 'KUBECONFIG')]) {
            for (row in selRows.reverse()) {
                if (completedOnly && !completed.any { it.size() == 2 && it[0] == clusterName && it[1] == row.serviceName }) continue
                def release = releaseName(row)
                echo ">> ${actionText} Helm release: ${release}"
                sh "helm rollback ${shellQuote(release)} --namespace ${shellQuote(profile)} --wait --timeout 5m"
            }
        }
    }
}

return [
    parseDeployableRows: parseDeployableRows,
    shellQuote: shellQuote,
    selectDeployableRows: selectDeployableRows,
    rowsToTsv: rowsToTsv,
    disabledHelmServiceArgs: disabledHelmServiceArgs,
    resolveBuildTriggerName: resolveBuildTriggerName,
    updateBuildDescription: updateBuildDescription,
    executeK8sRollback: executeK8sRollback,
    releaseName: releaseName
]

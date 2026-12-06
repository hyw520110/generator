def call(env, params) {
    return { String result ->
        def status = (result ?: 'SUCCESS').trim().toUpperCase()
        def policy = params.feishu_notify_policy ?: 'failure_only'
        def allowed = policy == 'always' || (policy == 'failure_or_unstable' && ['FAILURE', 'UNSTABLE'].contains(status)) || (policy == 'failure_only' && status == 'FAILURE')
        if (!allowed) { echo "飞书通知跳过：结果=${status}，策略=${policy}"; return }
        def webhookId = params.feishu_webhook_credentials_id?.trim() ?: env.FEISHU_WEBHOOK_CREDENTIALS_ID
        def secretId = params.feishu_secret_credentials_id?.trim() ?: env.FEISHU_SECRET_CREDENTIALS_ID
        if (!webhookId) { echo '飞书通知未配置凭据，跳过'; return }
        def bindings = [string(credentialsId: webhookId, variable: 'CI_FEISHU_WEBHOOK')]
        if (secretId) bindings << string(credentialsId: secretId, variable: 'CI_FEISHU_SECRET')
        def helperDir = params.jenkins_dir ?: 'jenkins'
        if (!(helperDir ==~ /[A-Za-z0-9_.\/-]+/) || helperDir.startsWith('/') || helperDir.tokenize('/').contains('..')) error 'Jenkins 配套目录无效'
        def temporary = ".ci-notify-${java.util.UUID.randomUUID()}"
        try {
            dir(temporary) {
                sh 'chmod 700 .'
                writeFile file: 'message.txt', encoding: 'UTF-8', text: """CI/CD ${status}
构建: #${env.BUILD_NUMBER ?: '-'}
触发: ${env.BUILD_TRIGGER_NAME ?: '-'}
环境: ${params.profile ?: '-'}
服务: ${env.TARGET_SERVICES ?: '-'}
提交: ${env.GIT_COMMIT_SUMMARY ?: '-'}
分支: ${env.SAFE_BRANCH ?: params.branch ?: '-'}
链接: ${env.BUILD_URL ?: '-'}"""
                withCredentials(bindings) {
                    sh """#!/usr/bin/env bash
set +x
set -euo pipefail
python3 '../${helperDir}/ci/feishu.py' --text-file message.txt
"""
                }
            }
        } finally {
            dir(temporary) { deleteDir() }
        }
    }
}
return this

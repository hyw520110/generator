import antdZhCN from 'ant-design-vue/es/locale/zh_CN'
import 'moment/locale/zh-cn'

const components = {
  antLocale: antdZhCN,
  momentName: 'zh-cn',
  momentLocale: {}
}

const locale = {
  'message': '-',
  'menu.home': '首页',
  'menu.dashboard': '仪表盘',
  'menu.dashboard.analysis': '分析页',
  'menu.dashboard.monitor': '监控页',
  'menu.dashboard.workplace': '工作台',
  'layouts.usermenu.dialog.title': '提示',
  'layouts.usermenu.dialog.content': '确定要退出登录吗？',
  'app.setting.pagestyle': '整体风格设置',
  'app.setting.pagestyle.light': '亮色菜单风格',
  'app.setting.pagestyle.dark': '暗色菜单风格',
  'app.setting.pagestyle.realdark': '暗黑模式',
  'app.setting.themecolor': '主题色',
  'app.setting.navigationmode': '导航模式',
  'app.setting.content-width': '内容区域宽度',
  'app.setting.fixedheader': '固定页头',
  'app.setting.fixedsidebar': '固定侧边菜单',
  'app.setting.sidemenu': '侧边菜单布局',
  'app.setting.topmenu': '顶部菜单布局',
  'app.setting.content-width.fixed': '定宽',
  'app.setting.content-width.fluid': '流式',
  'app.setting.othersettings': '其他设置',
  'app.setting.weakmode': '色弱模式',
  'app.setting.copy': '复制设置',
  'app.setting.loading': '正在加载主题',
  'app.setting.copyinfo': '复制成功，请替换 src/config/defaultSettings.js 中的默认配置',
  'app.setting.production.hint': '设置面板仅在开发环境显示，生产环境请手动修改配置'
}

export default {
  ...components,
  ...locale
}

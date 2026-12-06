import T from 'ant-design-vue/es/table/Table'
import get from 'lodash.get'
import dayjs from 'dayjs'
import { SettingOutlined } from '@ant-design/icons-vue'
import './index.less'

const ISO_DATE_PATTERN = /^\d{4}-\d{2}-\d{2}$/
const ISO_DATE_TIME_PATTERN = /^\d{4}-\d{2}-\d{2}[T\s]\d{2}:\d{2}/
const TIME_PATTERN = /^\d{2}:\d{2}(?::\d{2})?(?:\.\d+)?$/

function getTemporalType (value, column = {}) {
  const valueType = column.valueType
  if (['date', 'dateTime', 'time'].includes(valueType)) return valueType

  const fieldName = String(column.dataIndex || '')
  if (/(?:dateTime|timestamp|createdAt|updatedAt|deletedAt|startedAt|endedAt|Time)$/i.test(fieldName)) {
    return 'dateTime'
  }
  if (/(?:Date|Day)$/i.test(fieldName)) return 'date'

  if (typeof value === 'string') {
    if (ISO_DATE_TIME_PATTERN.test(value)) return 'dateTime'
    if (ISO_DATE_PATTERN.test(value)) return 'date'
    if (TIME_PATTERN.test(value)) return 'time'
  }
  return null
}

function formatTableCell (value, column) {
  if (value === null || value === undefined || value === '') return value

  const temporalType = getTemporalType(value, column)
  if (!temporalType) return value

  if (temporalType === 'date' && /^\d{4}-\d{2}-\d{2}/.test(String(value))) {
    return String(value).slice(0, 10)
  }
  if (temporalType === 'time' && TIME_PATTERN.test(String(value))) {
    return String(value).slice(0, 8)
  }

  const parsed = dayjs(value)
  if (!parsed.isValid()) return value
  if (temporalType === 'date') return parsed.format('YYYY-MM-DD')
  if (temporalType === 'time') return parsed.format('HH:mm:ss')
  return parsed.format('YYYY-MM-DD HH:mm:ss')
}

function getEnumFilters (title) {
  if (!title || typeof title !== 'string') return null
  const matched = title.match(/[（(]([^()（）]+)[)）]/)
  if (!matched) return null
  const values = matched[1].split(/[,，]/).map(value => value.trim()).filter(Boolean)
  if (values.length < 2 || values.some(value => !/^[A-Z][A-Z0-9_-]*$/.test(value))) return null
  return values.map(value => ({ text: value, value }))
}

export default {
  components: {
    SettingOutlined
  },
  data () {
    return {
      needTotalList: [],

      selectedRows: [],
      selectedRowKeys: [],

      localLoading: false,
      localDataSource: [],
      localPagination: Object.assign({}, this.pagination),
      
      // 列选择器相关
      columnSettingsVisible: false,
      visibleColumns: []
    }
  },
  props: Object.assign({}, T.props, {
    rowKey: {
      type: [String, Function],
      default: 'key'
    },
    data: {
      type: Function,
      required: true
    },
    pageNum: {
      type: Number,
      default: 1
    },
    pageSize: {
      type: Number,
      default: 10
    },
    showSizeChanger: {
      type: Boolean,
      default: true
    },
    size: {
      type: String,
      default: 'default'
    },
    /**
     * alert: {
     *   show: true,
     *   clear: Function
     * }
     */
    alert: {
      type: [Object, Boolean],
      default: null
    },
    rowSelection: {
      type: Object,
      default: null
    },
    /** @Deprecated */
    showAlertInfo: {
      type: Boolean,
      default: false
    },
    showPagination: {
      type: [String, Boolean],
      default: true
    },
    /**
     * enable page URI mode
     *
     * e.g:
     * /users/1
     * /users/2
     * /users/3?queryParam=test
     * ...
     */
    pageURI: {
      type: Boolean,
      default: false
    },
    // 是否显示列选择器
    showColumnSettings: {
      type: Boolean,
      default: true
    },
    // 是否启用横向滚动
    scroll: {
      type: Object,
      default: () => ({ x: 'max-content' })
    }
  }),
  watch: {
    'localPagination.current' (val) {
      this.pageURI && this.$router.push({
        ...this.$route,
        name: this.$route.name,
        params: Object.assign({}, this.$route.params, {
          pageNo: val
        })
      })
    },
    pageNum (val) {
      Object.assign(this.localPagination, {
        current: val
      })
    },
    pageSize (val) {
      Object.assign(this.localPagination, {
        pageSize: val
      })
    },
    showSizeChanger (val) {
      Object.assign(this.localPagination, {
        showSizeChanger: val
      })
    }
  },
  created () {
    const { pageNo } = this.$route.params
    const localPageNum = this.pageURI && (pageNo && parseInt(pageNo)) || this.pageNum
    this.localPagination = ['auto', true].includes(this.showPagination) && Object.assign({}, this.localPagination, {
      current: localPageNum,
      pageSize: this.pageSize,
      showSizeChanger: this.showSizeChanger,
      showQuickJumper: true,
      showTotal: total => '共 ' + total + ' 条',
      hideOnSinglePage: this.showPagination === 'auto'
    }) || false
    this.needTotalList = this.initTotalList(this.columns)
    // 初始化可见列
    this.initVisibleColumns()
    this.loadData()
  },
  mounted () {
    this.syncSorterTooltips()
  },
  updated () {
    this.syncSorterTooltips()
  },
  methods: {
    /**
     * Ant Design Vue 4.1 的排序提示会覆盖整个表头。这里关闭原生提示，
     * 仅在排序图标自身的悬浮区域显示下一步操作，避免与完整标题提示重叠。
     */
    syncSorterTooltips () {
      this.$nextTick(() => {
        if (!this.$el) return
        this.$el.querySelectorAll('.ant-table-column-sorter').forEach(sorter => {
          let tooltip = '点击升序'
          if (sorter.querySelector('.ant-table-column-sorter-up.active')) {
            tooltip = '点击降序'
          } else if (sorter.querySelector('.ant-table-column-sorter-down.active')) {
            tooltip = '取消排序'
          }
          sorter.setAttribute('data-sort-tooltip', tooltip)
          sorter.setAttribute('aria-label', tooltip)
        })
      })
    },
    /**
     * 初始化可见列
     */
    initVisibleColumns () {
      if (this.columns && this.columns.length > 0) {
        this.visibleColumns = this.columns.map(col => ({
          ...col,
          visible: col.visible !== false // 默认可见
        }))
      }
    },
    /**
     * 切换列的可见性
     */
    toggleColumnVisible (dataIndex) {
      const col = this.visibleColumns.find(c => c.dataIndex === dataIndex)
      if (col) {
        col.visible = !col.visible
      }
    },
    /**
     * 重置列显示
     */
    resetColumnSettings () {
      this.visibleColumns.forEach(col => {
        col.visible = true
      })
    },
    /**
     * 表格重新加载方法
     * 如果参数为 true, 则强制刷新到第一页
     * @param Boolean bool
     */
    refresh (bool = false) {
      bool && (this.localPagination = Object.assign({}, {
        current: 1, pageSize: this.pageSize
      }))
      this.loadData()
    },
    /**
     * 加载数据方法
     * @param {Object} pagination 分页选项器
     * @param {Object} filters 过滤条件
     * @param {Object} sorter 排序条件
     */
    loadData (pagination, filters, sorter) {
      this.localLoading = true
      const normalizedFilters = Object.keys(filters || {}).reduce((result, key) => {
        const value = filters[key]
        if (Array.isArray(value)) {
          if (value.length === 1) result[key] = value[0]
          if (value.length > 1) result[key] = value.join(',')
        } else if (value !== null && value !== undefined && value !== '') {
          result[key] = value
        }
        return result
      }, {})
      const parameter = Object.assign({
        pageNum: (pagination && pagination.current) ||
          this.showPagination && this.localPagination.current || this.pageNum,
        pageSize: (pagination && pagination.pageSize) ||
          this.showPagination && this.localPagination.pageSize || this.pageSize
      },
      (sorter && sorter.field && {
        sortField: sorter.field
      }) || {},
      (sorter && sorter.order && {
        sortOrder: sorter.order
      }) || {}, {
        ...normalizedFilters
      }
      )
      const result = this.data(parameter)
      // 对接自己的通用数据接口需要修改下方代码中的 r.pageNo, r.totalCount, r.data
      // eslint-disable-next-line
      if ((typeof result === 'object' || typeof result === 'function') && typeof result.then === 'function') {
        result.then(r => {
          this.localPagination = this.showPagination && Object.assign({}, this.localPagination, {
            current: r.current, // 返回结果中的当前分页数
            total: r.total, // 返回结果中的总记录数
            showSizeChanger: this.showSizeChanger,
            showQuickJumper: true,
            showTotal: total => '共 ' + total + ' 条',
            hideOnSinglePage: this.showPagination === 'auto',
            pageSize: (pagination && pagination.pageSize) ||
              this.localPagination.pageSize
          }) || false
          // 为防止删除数据后导致页面当前页面数据长度为 0 ,自动翻页到上一页
          if (r.records.length === 0 && this.showPagination && this.localPagination.current > 1) {
            this.localPagination.current--
            this.loadData()
            return
          }

          // 这里用于判断接口是否有返回 r.totalCount 且 this.showPagination = true 且 pageNo 和 pageSize 存在 且 totalCount 小于等于 pageNo * pageSize 的大小
          // 当情况满足时，表示数据不满足分页大小，关闭 table 分页功能
          try {
            this.localPagination.hideOnSinglePage = this.showPagination === 'auto'
          } catch (e) {
            this.localPagination = false
          }
          this.localDataSource = r.records // 返回结果中的数组数据
          this.localLoading = false
        })
      }
    },
    initTotalList (columns) {
      const totalList = []
      columns && columns instanceof Array && columns.forEach(column => {
        if (column.needTotal) {
          totalList.push({
            ...column,
            total: 0
          })
        }
      })
      return totalList
    },
    /**
     * 用于更新已选中的列表数据 total 统计
     * @param selectedRowKeys
     * @param selectedRows
     */
    updateSelect (selectedRowKeys, selectedRows) {
      this.selectedRows = selectedRows
      this.selectedRowKeys = selectedRowKeys
      const list = this.needTotalList
      this.needTotalList = list.map(item => {
        return {
          ...item,
          total: selectedRows.reduce((sum, val) => {
            const total = sum + parseInt(get(val, item.dataIndex))
            return isNaN(total) ? 0 : total
          }, 0)
        }
      })
    },
    /**
     * 清空 table 已选中项
     */
    clearSelected () {
      if (this.rowSelection) {
        this.rowSelection.onChange([], [])
        this.updateSelect([], [])
      }
    },
    /**
     * 处理交给 table 使用者去处理 clear 事件时，内部选中统计同时调用
     * @param callback
     * @returns {*}
     */
    renderClear (callback) {
      if (this.selectedRowKeys.length <= 0) return null
      return (
        <a style="margin-left: 24px" onClick={() => {
          callback()
          this.clearSelected()
        }}>清空</a>
      )
    },
    renderAlert () {
      // 绘制统计列数据
      const needTotalItems = this.needTotalList.map((item) => {
        return (<span style="margin-right: 12px">
          {item.title}总计 <a style="font-weight: 600">{!item.customRender ? item.total : item.customRender(item.total)}</a>
        </span>)
      })

      // 绘制 清空 按钮
      const clearItem = (typeof this.alert.clear === 'boolean' && this.alert.clear) ? (
        this.renderClear(this.clearSelected)
      ) : (this.alert !== null && typeof this.alert.clear === 'function') ? (
        this.renderClear(this.alert.clear)
      ) : null

      // 绘制 alert 组件 - Vue 3 兼容写法
      const messageSlot = () => (
        <span>
          <span style="margin-right: 12px">已选择: <a style="font-weight: 600">{this.selectedRows.length}</a></span>
          {needTotalItems}
          {clearItem}
        </span>
      )

      return (
        <a-alert showIcon={true} style="margin-bottom: 16px" v-slots={{ message: messageSlot }} />
      )
    }
  },

  render () {
    const props = {}
    const localKeys = Object.keys(this.$data)
    const showAlert = (typeof this.alert === 'object' && this.alert !== null && this.alert.show) && typeof this.rowSelection.selectedRowKeys !== 'undefined' || this.alert

    Object.keys(T.props).forEach(k => {
      const localKey = `local${k.substring(0, 1).toUpperCase()}${k.substring(1)}`
      if (localKeys.includes(localKey)) {
        props[k] = this[localKey]
        return props[k]
      }
      if (k === 'rowSelection') {
        if (showAlert && this.rowSelection) {
          // 如果需要使用alert，则重新绑定 rowSelection 事件
          props[k] = {
            ...this.rowSelection,
            selectedRows: this.selectedRows,
            selectedRowKeys: this.selectedRowKeys,
            onChange: (selectedRowKeys, selectedRows) => {
              this.updateSelect(selectedRowKeys, selectedRows)
              typeof this[k].onChange !== 'undefined' && this[k].onChange(selectedRowKeys, selectedRows)
            }
          }
          return props[k]
        } else if (!this.rowSelection) {
          // 如果没打算开启 rowSelection 则清空默认的选择项
          props[k] = null
          return props[k]
        }
      }
      this[k] && (props[k] = this[k])
      return props[k]
    })
    
    // Vue 3 兼容的插槽处理
    const slots = {}
    for (const name in this.$slots) {
      slots[name] = this.$slots[name]
    }
    
    /**
     * 截取表头标题：冒号或逗号前的内容
     * @param {string} title - 原始标题
     * @returns {object} { title: 截断后的标题, fullTitle: 完整标题(如果有分隔符) }
     */
    const getShortTitle = (title) => {
      if (!title || typeof title !== 'string') return { title }
      // 英文冒号、中文冒号、中文逗号
      const colonIndex = title.indexOf(':')
      const cnColonIndex = title.indexOf('\uFF1A')
      const cnCommaIndex = title.indexOf('\uFF0C')
      const parenthesisIndex = title.indexOf('(')
      const cnParenthesisIndex = title.indexOf('\uFF08')
      // 取所有分隔符中最早出现的位置
      const validIndices = [colonIndex, cnColonIndex, cnCommaIndex, parenthesisIndex, cnParenthesisIndex].filter(i => i >= 0)
      if (validIndices.length === 0) return { title }
      const splitIndex = Math.min(...validIndices)
      if (splitIndex > 0) {
        return {
          title: title.substring(0, splitIndex).trim(),
          fullTitle: title
        }
      }
      return { title }
    }
    
    // 处理列配置
    const processedColumns = this.visibleColumns.filter(col => col.visible).map(col => {
      const columnConfig = { ...col }
      const originalTitle = col.fullTitle || col.title
      // 处理表头标题：检测冒号或逗号，截断显示
      if (originalTitle && typeof originalTitle === 'string') {
        const { title: shortTitle, fullTitle } = getShortTitle(originalTitle)
        if (fullTitle) {
          columnConfig.title = shortTitle
          columnConfig.fullTitle = fullTitle
        }
        const enumFilters = getEnumFilters(originalTitle)
        if (enumFilters && !columnConfig.filters) {
          columnConfig.filters = enumFilters
          columnConfig.filterMultiple = false
        }
      }
      // 添加文本省略和最大宽度
      if (!col.width && col.dataIndex !== 'serial' && col.dataIndex !== 'action') {
        columnConfig.ellipsis = {
          showTitle: false
        }
        columnConfig.customRender = ({ text }) => (
          <a-tooltip title={text} placement="top">
            {text}
          </a-tooltip>
        )
      }
      return columnConfig
    })
    
    // 添加横向滚动
    if (this.scroll && !props.scroll) {
      props.scroll = this.scroll
    }
    // 完整标题由 headerCell tooltip 展示；排序图标提示由 syncSorterTooltips 独立处理。
    props.showSorterTooltip = false

    // 准备 v-slots，透传所有插槽
    const vSlots = {}
    Object.keys(this.$slots).forEach(key => {
      vSlots[key] = this.$slots[key]
    })
    // Ant Design Vue 会规范化列对象，导致 fullTitle 等扩展字段在 headerCell 中丢失。
    // 按 dataIndex 还原为处理后的列，确保标题 tooltip 只绑定标题文字区域。
    if (this.$slots.headerCell) {
      const headerCell = this.$slots.headerCell
      vSlots.headerCell = slotProps => {
        const column = processedColumns.find(item => item.dataIndex === slotProps.column?.dataIndex) || slotProps.column
        return headerCell({ ...slotProps, column })
      }
    }
    // 仅格式化传给单元格插槽的展示值，record 仍保留后端原始值。
    if (this.$slots.bodyCell) {
      const bodyCell = this.$slots.bodyCell
      vSlots.bodyCell = slotProps => bodyCell({
        ...slotProps,
        text: formatTableCell(slotProps.text, slotProps.column)
      })
    }

    const table = (
      <a-table {...props} columns={processedColumns} v-slots={vSlots} onChange={this.loadData} />
    )
    
    // 列选择器组件
    const columnSettingsMenu = (
      <a-menu>
        <a-menu-item-group title="列设置">
          {this.visibleColumns.map(col => (
            <a-menu-item key={col.dataIndex}>
              <a-checkbox 
                checked={col.visible} 
                onChange={() => this.toggleColumnVisible(col.dataIndex)}
              >
                {typeof col.title === 'function' ? col.title() : col.title}
              </a-checkbox>
            </a-menu-item>
          ))}
        </a-menu-item-group>
        <a-menu-divider />
        <a-menu-item onClick={this.resetColumnSettings}>
          重置
        </a-menu-item>
      </a-menu>
    )
    
    const columnSettings = this.showColumnSettings ? (
      <a-dropdown trigger={['click']} visible={this.columnSettingsVisible} onVisibleChange={(visible) => { this.columnSettingsVisible = visible }} overlay={columnSettingsMenu}>
        <a-button style="margin-left: 8px" size="small" icon={<setting-outlined />}>
          列设置
        </a-button>
      </a-dropdown>
    ) : null

    return (
      <div class="table-wrapper">
        { showAlert ? this.renderAlert() : null }
        <div style="margin-bottom: 8px; display: flex; justify-content: flex-end;">
          {columnSettings}
        </div>
        { table }
      </div>
    )
  }
}

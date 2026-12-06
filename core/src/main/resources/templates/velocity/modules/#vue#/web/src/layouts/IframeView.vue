<template>
  <iframe
    :id="id"
    :src="url"
    frameborder="0"
    width="100%"
    :style="{ height }"
    scrolling="auto"></iframe>
</template>

<script>

export default {
  name: 'IframeView',
  data () {
    return {
      url: '',
      id: '',
      height: 'calc(100vh - 132px)'
    }
  },
  created () {
    this.goUrl()
  },
  updated () {
    this.goUrl()
  },
  watch: {
    $route (to, from) {
      this.goUrl()
    }
  },
  methods: {
    goUrl () {
      let url = this.$route.meta.url
      if (url !== null && url !== undefined) {
        // 相对工具地址由 Vite/Nginx 同源反向代理，避免浏览器阻止 iframe。
        this.url = url
      }
    }
  }
}
</script>

<style scoped>
iframe {
  width: 100%;
  border: none;
}
</style>

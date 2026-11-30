import { defineConfig } from 'vitepress'

export default defineConfig({
  base: '/ClashYuer/',
  cleanUrls: false,
  lastUpdated: false,
  head: [
    ['link', { rel: 'icon', type: 'image/png', href: '/ClashYuer/logo.png' }],
  ],
  themeConfig: {
    logo: '/logo.png',
    socialLinks: [
      { icon: 'github', link: 'https://github.com/measca/ClashYuer' },
    ],
    search: {
      provider: 'local',
      options: {
        locales: {
          root: {
            translations: {
              button: {
                buttonText: '搜索文档',
                buttonAriaLabel: '搜索文档',
              },
              modal: {
                noResultsText: '未找到相关内容',
                resetButtonTitle: '清除查询条件',
                footer: {
                  selectText: '选择',
                  navigateText: '切换',
                  closeText: '关闭',
                },
              },
            },
          },
        },
      },
    },
  },
  locales: {
    root: {
      label: '简体中文',
      lang: 'zh-CN',
      title: 'ClashYuer',
      description: '原生 Swift 6.2 打造的超轻量 macOS Mihomo 状态栏客户端',
      themeConfig: {
        nav: [
          { text: '首页', link: '/' },
          { text: '快速开始', link: '/guide/getting-started' },
          { text: '核心功能', link: '/features/subscriptions' },
          { text: '常见问题', link: '/faq/' },
          {
            text: '下载 v1.0.0',
            items: [
              {
                text: '下载 DMG 安装镜像',
                link: 'https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg',
              },
              {
                text: '下载 ZIP 压缩包',
                link: 'https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip',
              },
              {
                text: '历史版本 (Releases)',
                link: 'https://github.com/measca/ClashYuer/releases',
              },
            ],
          },
        ],
        sidebar: [
          {
            text: '快速上手',
            items: [
              { text: '安装与三步快速配置', link: '/guide/getting-started' },
              { text: '状态栏与 5 态图标说明', link: '/guide/statusbar' },
            ],
          },
          {
            text: '核心功能',
            items: [
              { text: '订阅管理与 age 加密订阅', link: '/features/subscriptions' },
              { text: '系统代理、PAC 与 TUN 模式', link: '/features/network' },
              { text: '4 阶段 YAML 覆写详解', link: '/features/overrides' },
              { text: '连接洞察、测速与内核维护', link: '/features/monitoring-and-core' },
            ],
          },
          {
            text: '帮助与排障',
            items: [
              { text: '常见问题与彻底卸载', link: '/faq/' },
            ],
          },
        ],
        outline: {
          label: '本页目录',
          level: [2, 3],
        },
        docFooter: {
          prev: '上一篇',
          next: '下一篇',
        },
        darkModeSwitchLabel: '外观',
        lightModeSwitchTitle: '切换到浅色模式',
        darkModeSwitchTitle: '切换到深色模式',
        sidebarMenuLabel: '菜单',
        returnToTopLabel: '回到顶部',
        footer: {
          message: '基于 GPL-3.0 协议开源 · 仅为本地 GUI 管理工具，不包含代理内核与节点服务',
          copyright: 'Copyright © 2026 ClashYuer Contributors',
        },
      },
    },
    en: {
      label: 'English',
      lang: 'en-US',
      title: 'ClashYuer',
      description: 'Ultra-lightweight native Swift 6.2 macOS menu bar client for Mihomo',
      themeConfig: {
        nav: [
          { text: 'Home', link: '/en/' },
          { text: 'Quick Start', link: '/en/guide/getting-started' },
          {
            text: 'Download',
            items: [
              {
                text: 'Download DMG Installer',
                link: 'https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.dmg',
              },
              {
                text: 'Download ZIP Archive',
                link: 'https://github.com/measca/ClashYuer/releases/latest/download/ClashYuer.zip',
              },
              {
                text: 'All Releases',
                link: 'https://github.com/measca/ClashYuer/releases',
              },
            ],
          },
        ],
        sidebar: {
          '/en/': [
            {
              text: 'Guide',
              items: [
                { text: 'Installation & Quick Start', link: '/en/guide/getting-started' },
              ],
            },
          ],
        },
        footer: {
          message: 'Released under the GPL-3.0 License · Pure GUI frontend without bundled cores or proxy servers',
          copyright: 'Copyright © 2026 ClashYuer Contributors',
        },
      },
    },
  },
})

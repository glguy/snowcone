'use strict'

// Keeps the screenshots' text (gen/screens.lua) out of the search index:
// its times, nicks and addresses would match searches that aren't about
// them. The search extension reads every page as it will be published,
// on beforePublish. Just before, this blanks each screen, and just after,
// puts it back, so the published page still has it. Antora runs an
// event's listeners in the order they were added, so this extension is
// listed before the search extension in the playbook, and adds its second
// listener once every extension has registered (contextStarted).

// A screen is one line of HTML (screens.lua writes it so), its own
const SCREEN = /<div class="screen-frame">[^\n]*/g

module.exports.register = function () {
  const published = new Map() // page -> its contents, screens and all

  this.on('beforePublish', ({ contentCatalog }) => {
    for (const page of contentCatalog.getPages((it) => it.out)) {
      const html = page.contents.toString()
      if (!html.includes('<div class="screen-frame">')) continue
      published.set(page, page.contents)
      page.contents = Buffer.from(html.replace(SCREEN, '<div class="screen-frame"></div>'))
    }
  })

  this.once('contextStarted', () => {
    this.on('beforePublish', () => {
      for (const [page, contents] of published) page.contents = contents
      published.clear()
    })
  })
}

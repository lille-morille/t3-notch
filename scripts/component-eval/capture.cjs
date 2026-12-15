// Run against local, static pages. Keep browser metadata out of the picker.
const { chromium } = require('playwright')
const fs = require('node:fs')
const path = require('node:path')
const { pathToFileURL } = require('node:url')
const output = path.join(__dirname, 'cases')
async function capture() {
  const browser = await chromium.launch({executablePath: process.env.CHROMIUM})
  try {
    fs.mkdirSync(output, {recursive:true})
    for (const site of ['settings','checkout','inbox']) {
      for (const [device,width,height,scale] of [['desktop',1200,800,2],['phone',390,844,3]]) {
        for (const colorScheme of ['light','dark']) {
          const name = [site,device,colorScheme].join('-')
          const page = await browser.newPage({viewport:{width,height},deviceScaleFactor:scale,colorScheme})
          await page.goto(pathToFileURL(path.join(__dirname,site+'.html')).href)
          await page.addScriptTag({path:path.join(__dirname,'../../Extension/page.js')})
          const points = await page.evaluate(async () => {
            await document.fonts.ready
            const box = r => [r.x,r.y,r.width,r.height]
            const probes = []
            for (const target of document.querySelectorAll('button, input, a[href]')) {
              const rect = target.getBoundingClientRect()
              const parent = target.closest('[data-parent]').getBoundingClientRect()
              // The page author specifies the intended control. Verify the production
              // extension agrees even when the pointer is over a nested icon or span.
              for (const [spot,x] of [['center',rect.x+rect.width/2], ['padding',rect.right-9]]) {
                const y = rect.y+rect.height/2
                const hit = globalThis.__t3n.hit(x,y)
                const chosen = hit.nodes[hit.preferred]
                if (!target.contains(document.elementFromPoint(x,y)) ||
                    ![chosen.x,chosen.y,chosen.w,chosen.h].every((v,i)=>Math.abs(v-box(rect)[i])<0.01))
                  throw Error('Extension disagrees or target obscured: '+target.id)
                probes.push({id:target.id+'-'+spot,x,y,expected:box(rect),parent:box(parent)})
              }
            }
            return probes
          })
          if (!points.length) throw Error('No probes')
          const prefix = path.join(output,name)
          await page.screenshot({path:prefix+'.png',animations:'disabled'})
          fs.writeFileSync(prefix+'.json',JSON.stringify({width,height,scale,points},null,2)+'\n')
          await page.close()
        }
      }
    }
  } finally { await browser.close() }
}
capture().catch(e=>{console.error(e);process.exitCode=1})

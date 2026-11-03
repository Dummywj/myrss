/** In-memory OpenCLI-shaped fixture backend. Never imports or invokes OpenCLI. */
import { readFileSync, appendFileSync } from 'node:fs';
import { Type } from '@earendil-works/pi-ai';
import type { ExtensionAPI } from '@earendil-works/pi-coding-agent';
export default function(pi: ExtensionAPI) {
 const fixture = JSON.parse(readFileSync(process.env.MODEL_EVAL_CASE!, 'utf8'));
 let page = -1, count = 0;
 for (const name of ['opencli_navigate', 'opencli_read_page', 'opencli_next_page']) {
  pi.registerTool({name, label: name, description: name === 'opencli_navigate' ? 'Navigate to this task creator. No arguments; returns page metadata.' : name === 'opencli_read_page' ? 'Read current recorded page HTML or JSON.' : 'Move to next recorded page; returns metadata. Then read it.', parameters: Type.Object({}),
   async execute(_id, args) {
    count++;
    let error = count > 12 ? 'tool step limit' : Object.keys(args).length ? 'arguments forbidden' : null;
    if (!error) {
     if (name === 'opencli_navigate') page = 0;
     else if (page < 0) error = 'navigate first';
     else if (name === 'opencli_next_page') { if (page + 1 >= fixture.pages.length) error = 'no next page'; else page++; }
    }
    const current = fixture.pages[page];
    const data = error ? {error} : name === 'opencli_read_page' ? current : {page: current.page,has_next:current.has_next,url:current.url};
    appendFileSync(process.env.MODEL_EVAL_TOOL_LOG!, JSON.stringify({name,page:page+1,error,time:Date.now()})+'\n');
    return {content:[{type:'text',text:JSON.stringify(data)}],details:{},isError:!!error};
   }
  });
 }
}

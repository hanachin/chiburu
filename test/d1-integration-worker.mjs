import {openServices} from '../services.mjs';
import * as d1 from '../host/d1/sql.mjs';

export default {async fetch(request,env,ctx){
 const call=openServices({env,ctx,backends:{'d1://sql':d1}}).forRequest(request).call;
 await call('delete','d1://sql',{sql:'DELETE FROM articles'});
 const created=await call('write','d1://sql',{sql:'INSERT INTO articles(title, body) VALUES (?, ?)',params:['Hello','D1']});
 await call('write','d1://sql',{sql:'UPDATE articles SET title = ? WHERE id = ?',params:['Updated',created.last_row_id]});
 const rows=await call('read','d1://sql',{sql:'SELECT id, title, body FROM articles WHERE id = ?',params:[created.last_row_id]});
 const removed=await call('delete','d1://sql',{sql:'DELETE FROM articles WHERE id = ?',params:[created.last_row_id]});
 return Response.json({created,rows,removed});
}};

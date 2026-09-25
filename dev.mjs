import {createServer} from './server.mjs';
const app=await createServer();
await new Promise((resolve,reject)=>{app.server.once('error',reject);app.server.listen(Number(process.env.PORT??3000),'127.0.0.1',resolve);});
console.log(`App: http://127.0.0.1:${app.server.address().port}`);
for(const signal of ['SIGINT','SIGTERM'])process.once(signal,async()=>{await app.close();process.exit(0);});

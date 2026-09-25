const {compile}=require('./regexp-compile.cjs');
try{process.stdout.write(JSON.stringify(compile(JSON.parse(require('node:fs').readFileSync(0,'utf8'))))+'\n');}
catch(error){console.error(error.message);process.exitCode=1;}

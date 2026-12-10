// Build-only lexical renaming and formatting. No algebraic rewrites.
module.exports=({types:t})=>({manipulateOptions(options){
  options.minified=true;options.compact=true;options.comments=false;options.sourceMaps=false;
  Object.assign(options.generatorOpts,{minified:true,compact:true,comments:false,sourceMaps:false});
},visitor:{
ObjectProperty(p){
  // Only literal, noncomputed property names; preserve all values and ordering.
  if(!p.node.computed&&t.isStringLiteral(p.node.key)&&t.isValidIdentifier(p.node.key.value))p.node.key=t.identifier(p.node.key.value);
},
Program:{exit(program){
  const scopes=new Set([program.scope]),taken=new Set(),globals=new Set(),exported=new Set();
  program.traverse({Identifier(p){taken.add(p.node.name);},ReferencedIdentifier(p){if(!p.scope.getBinding(p.node.name))globals.add(p.node.name);},Scopable(p){scopes.add(p.scope);}});
  for(const stmt of program.get('body')){
    if(!stmt.isExportNamedDeclaration())continue;
    const decl=stmt.get('declaration');
    if(decl?.node)for(const name of Object.keys(decl.getBindingIdentifiers()))exported.add(name);
    for(const item of stmt.node.specifiers??[])if(item.local)exported.add(item.local.name);
  }
  const reserved=new Set(('do if in for let new try var case else enum eval null this true void with await break catch class const false super throw while yield delete export import public return static switch typeof default extends finally package private continue debugger function interface protected implements instanceof arguments').split(' '));
  const depth=s=>{let d=0;while(s.parent){d++;s=s.parent;}return d;};
  const ordered=[...scopes].sort((a,b)=>depth(a)-depth(b));
  // Temporary names prevent renaming one binding into another binding's old
  // name. Ancestors retain distinct names; sibling scopes can reuse names.
  let temporary=0;const renamed=new Map();
  for(const scope of ordered){
    const names=[];renamed.set(scope,names);
    for(const name of Object.keys(scope.bindings)){
      if(scope===program.scope&&exported.has(name))continue;
      let fresh;do{fresh='__chiburu_min_'+temporary++;}while(taken.has(fresh));taken.add(fresh);
      scope.rename(name,fresh);names.push(fresh);
    }
  }
  for(const scope of ordered){
    const used=new Set([...globals,...reserved,...exported]);
    for(let parent=scope.parent;parent;parent=parent.parent)for(const name of Object.keys(parent.bindings))used.add(name);
    for(const name of Object.keys(scope.bindings))used.add(name);
    let serial=0;
    for(const name of renamed.get(scope)){
      let candidate;do{let n=serial++;candidate='';do{candidate='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'[n%52]+candidate;n=Math.floor(n/52)-1;}while(n>=0);}while(used.has(candidate));
      used.add(candidate);scope.rename(name,candidate);
    }
  }
}}}});

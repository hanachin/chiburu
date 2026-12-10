// Rewrite only statically named module specifiers in the deferred module graph.
module.exports = function(){
  const source=(path,state)=>{if(path.node.source)path.node.source.value=state.opts.resolve(path.node.source.value);};
  return {manipulateOptions(options){options.sourceMaps=false;options.generatorOpts.sourceMaps=false;},visitor:{ImportDeclaration:source,ExportNamedDeclaration:source,ExportAllDeclaration:source,
    CallExpression(path,state){
      if(path.node.callee.type!=='Import')return;
      const arg=path.node.arguments[0];
      if(!arg||arg.type!=='StringLiteral')throw path.buildCodeFrameError('computed release import');
      arg.value=state.opts.resolve(arg.value);
    }
  }};
};

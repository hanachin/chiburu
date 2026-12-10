// No Unicode conversion: %FF is a byte, and '+' is special only in form mode.
const nibble=b=>b>=48&&b<=57?b-48:b>=65&&b<=70?b-55:b>=97&&b<=102?b-87:-1;
export function createURIService(){
  return {'decode-component'(input,form){
    const output=new Uint8Array(input.length);let n=0;
    for(let i=0;i<input.length;i++){
      const c=input[i];
      if(c===37){
        if(i+2>=input.length)return {ok:{valid:false,output:new Uint8Array()}};
        const hi=nibble(input[++i]),lo=nibble(input[++i]);
        if(hi<0||lo<0)return {ok:{valid:false,output:new Uint8Array()}};
        output[n++]=(hi<<4)|lo;
      }else output[n++]=form&&c===43?32:c;
    }
    return {ok:{valid:true,output:output.subarray(0,n)}};
  }};
}

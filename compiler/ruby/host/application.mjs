import contract from './generated/application.json' with {type:'json'};
import {encode,decode} from './codec.mjs';
const operation=contract.operations[0];
export const applicationContract=contract;
export function rackApplication(binding){
  return {async handle(request){
    const bytes=await binding.callBytes(encode(operation.params.request,request));
    const response=decode(operation.result.args[0],bytes);
    if(response.status<100||response.status>599)throw Error('Rack status');
    return response;
  }};
}

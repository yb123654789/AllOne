// 独立核对交付文件的 Ed25519 签名与 SHA-256。
const { createHash, createPublicKey, verify } = require('node:crypto');
const { readFileSync, statSync } = require('node:fs');
const path = require('node:path');
const root = process.argv[2];
const pub = Buffer.from(readFileSync(process.argv[3],'utf8').trim(),'base64');
if (pub.length !== 32) throw Error('key');
const key = createPublicKey({format:'der',type:'spki',key:Buffer.concat([
    Buffer.from('302a300506032b6570032100','hex'),pub
])});
const sums = readFileSync(path.join(root,'SHA256SUMS.txt'),'utf8').trim().split(/\r?\n/);
if (sums.length !== 3) throw Error('manifest');
for (const name of ['AllOne-v2.0.1.apk','AllOne_Setup_v2.0.1.exe','AllOne-v2.0.1-Windows.zip']) {
    const file=path.join(root,name);
    const hash=createHash('sha256').update(readFileSync(file)).digest('hex');
    if (!sums.includes(hash+'  '+name)) throw Error('file content');
    const sig=Buffer.from(readFileSync(file+'.sig','utf8').trim(),'base64');
    const message=Buffer.from('AllOne-v1\n'+name+'\n'+statSync(file).size+'\n'+hash+'\n');
    if (!verify(null,message,key,sig)) throw Error(name);
    message[10]^=1;
    if (verify(null,message,key,sig)) throw Error('tampering');
    console.log(name, hash, 'verified, tampering rejected');
}


'use strict';
// 端末どうしの受け渡し（HTTPS）で使う、自己署名の証明書を作る。iPhoneは、QRコードで受け取った指紋（SHA-256）と一致する証明書だけを信用する。
// Nodeには証明書を作る機能がないため、X.509（DER）を直接組み立てる。鍵はP-256、署名はECDSA・SHA-256。
const { createHash, generateKeyPairSync, randomBytes, sign } = require('node:crypto');
function Der(tag, ...parts) {
  const body = Buffer.concat(parts), size = body.length;
  const length = size < 0x80 ? [size] : size < 0x100 ? [0x81, size] : [0x82, size >> 8, size & 0xff];
  return Buffer.concat([Buffer.from([tag, ...length]), body]);
}
const Sequence = (...parts) => Der(0x30, ...parts), Oid = hex => Der(0x06, Buffer.from(hex, 'hex')), Octets = data => Der(0x04, data);
const ECDSA_SHA256 = Sequence(Oid('2a8648ce3d040302'));
const Time = date => { const text = date.toISOString().replace(/[-:T]|\.\d+/g, ''); return date.getUTCFullYear() < 2050 ? Der(0x17, Buffer.from(text.slice(2))) : Der(0x18, Buffer.from(text)); };
function SelfSigned({ name = 'Favecus Player', now = Date.now(), years = 20 } = {}) {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const subject = Sequence(Der(0x31, Sequence(Oid('550403'), Der(0x0c, Buffer.from(name))))), serial = randomBytes(16); serial[0] = serial[0] & 0x3f | 0x40; // 正の整数で、先頭が0にならない
  const from = new Date(now - 86400000), until = new Date(now); until.setUTCFullYear(until.getUTCFullYear() + years);
  const extensions = Der(0xa3, Sequence(
    Sequence(Oid('551d13'), Der(0x01, Buffer.from([0xff])), Octets(Sequence())),
    Sequence(Oid('551d25'), Octets(Sequence(Oid('2b06010505070301')))),
    Sequence(Oid('551d11'), Octets(Sequence(Der(0x82, Buffer.from('favecus-player.local')))))));
  const body = Sequence(Der(0xa0, Der(0x02, Buffer.from([2]))), Der(0x02, serial), ECDSA_SHA256, subject, Sequence(Time(from), Time(until)), subject, publicKey.export({ type: 'spki', format: 'der' }), extensions);
  const der = Sequence(body, ECDSA_SHA256, Der(0x03, Buffer.from([0]), sign('sha256', body, privateKey)));
  return { key: privateKey.export({ type: 'pkcs8', format: 'pem' }), cert: `-----BEGIN CERTIFICATE-----\n${der.toString('base64').match(/.{1,64}/g).join('\n')}\n-----END CERTIFICATE-----\n`, fingerprint: createHash('sha256').update(der).digest('base64url') };
}
module.exports = { SelfSigned };

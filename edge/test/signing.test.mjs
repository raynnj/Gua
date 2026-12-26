import test from "node:test";
import assert from "node:assert/strict";
import crypto from "node:crypto";
import {
  buildLivePushCredentials,
  buildOssV1Authorization,
  buildRtsPlayUrl,
  createArtcBase64Token,
  md5Hex,
} from "../src/signing.js";
import { computeMediaSignature } from "../src/auth.js";

test("ARTC Base64 token matches specs/signing.md official test vector", async () => {
  const { token, expireAt } = await createArtcBase64Token({
    appId: "abc",
    appKey: "abckey",
    channelId: "abcChannel",
    userId: "abcUser",
    nonce: "",
    expireAtSeconds: 1699423634,
  });

  assert.equal(expireAt, 1699423634);
  const decoded = JSON.parse(Buffer.from(token, "base64").toString("utf8"));
  assert.deepEqual(decoded, {
    appid: "abc",
    channelid: "abcChannel",
    userid: "abcUser",
    nonce: "",
    timestamp: 1699423634,
    token: "3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31",
  });
});

test("MD5 and Live A-type URL auth match specs/signing.md test vector", () => {
  const expectedMd5 = "d80048402a2d30483ff53814d0d479b8";
  assert.equal(md5Hex("/gua/laowang-1765803600-0-0-testLiveKey123"), expectedMd5);
  assert.equal(md5Hex(""), "d41d8cd98f00b204e9800998ecf8427e");
  assert.equal(md5Hex("中文测试"), crypto.createHash("md5").update("中文测试").digest("hex"));

  const push = buildLivePushCredentials({
    pushDomain: "https://push.example.com/",
    appName: "gua",
    streamName: "laowang",
    authKey: "testLiveKey123",
    expireAtSeconds: 1765803600,
    rand: "0",
    uid: "0",
  });
  assert.equal(push.expireAt, 1765803600);
  assert.equal(push.ertmp.server, "rtmp://push.example.com/gua");
  assert.equal(push.ertmp.streamKey, `laowang?auth_key=1765803600-0-0-${expectedMd5}`);
  assert.equal(push.ertmp.fullUrl, `rtmp://push.example.com/gua/laowang?auth_key=1765803600-0-0-${expectedMd5}`);
  assert.equal(push.whipUrl, `https://push.example.com/gua/laowang?auth_key=1765803600-0-0-${expectedMd5}`);

  const play = buildRtsPlayUrl({
    playDomain: "play.example.com",
    appName: "gua",
    streamName: "laowang",
    authKey: "testLiveKey123",
    expireAtSeconds: 1765803600,
    rand: "0",
    uid: "0",
  });
  assert.equal(play.playUrl, `artc://play.example.com/gua/laowang?auth_key=1765803600-0-0-${expectedMd5}`);
});

test("ESA edge media HMAC-SHA256 matches specs/signing.md §3 vector", async () => {
  const sig = await computeMediaSignature(
    "test-app-token",
    "20261226/a1b2c3d4e5f6.webp",
    1766709000
  );
  assert.equal(
    sig,
    "a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670"
  );
});

test("OSS V1 Authorization header matches Node crypto HMAC-SHA1", async () => {
  const gmtDate = "Sat, 26 Dec 2026 08:00:00 GMT";
  const auth = await buildOssV1Authorization({
    accessKeyId: "ak_demo",
    accessKeySecret: "sk_secret_123",
    method: "PUT",
    contentType: "application/octet-stream",
    gmtDate,
    bucket: "demo-bucket",
    objectKey: "gua/storage/20261226/abc123.bin",
    subResource: "partNumber=2&uploadId=up_99",
  });

  const stringToSign = `PUT\n\napplication/octet-stream\n${gmtDate}\n/demo-bucket/gua/storage/20261226/abc123.bin?partNumber=2&uploadId=up_99`;
  const expectedSig = crypto
    .createHmac("sha1", "sk_secret_123")
    .update(stringToSign)
    .digest("base64");
  assert.equal(auth, `OSS ak_demo:${expectedSig}`);
});

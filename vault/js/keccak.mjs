// keccak256 (the original Keccak padding used by Ethereum, not NIST SHA3-256). No dependencies.
// The 1600-bit state is 25 lanes of 64 bits, each kept as two 32-bit halves (lo, hi) in a Uint32Array.

const RC = new Uint32Array([
  // [lo, hi] for rounds 0..23
  0x00000001, 0x00000000, 0x00008082, 0x00000000, 0x0000808a, 0x80000000, 0x80008000, 0x80000000,
  0x0000808b, 0x00000000, 0x80000001, 0x00000000, 0x80008081, 0x80000000, 0x00008009, 0x80000000,
  0x0000008a, 0x00000000, 0x00000088, 0x00000000, 0x80008009, 0x00000000, 0x8000000a, 0x00000000,
  0x8000808b, 0x00000000, 0x0000008b, 0x80000000, 0x00008089, 0x80000000, 0x00008003, 0x80000000,
  0x00008002, 0x80000000, 0x00000080, 0x80000000, 0x0000800a, 0x00000000, 0x8000000a, 0x80000000,
  0x80008081, 0x80000000, 0x00008080, 0x80000000, 0x80000001, 0x00000000, 0x80008008, 0x80000000,
]);

// rho rotation for lane x + 5y, and the pi destination: lane (x, y) moves to (y, 2x + 3y).
const ROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
const PI = new Uint8Array(25);
for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) PI[x + 5 * y] = y + 5 * ((2 * x + 3 * y) % 5);

const B = new Uint32Array(50);
const C = new Uint32Array(10);
// Precomputed tables (no % in the hot loop).
const X1 = [2, 4, 6, 8, 0]; // 2 * ((x + 1) % 5)
const X4 = [8, 0, 2, 4, 6]; // 2 * ((x + 4) % 5)
const RL = new Uint8Array(25); // left shift applied to the half that becomes lo
const SW = new Uint8Array(25); // 1 if the halves swap (rotation >= 32)
for (let i = 0; i < 25; i++) {
  SW[i] = ROT[i] >= 32 ? 1 : 0;
  RL[i] = ROT[i] % 32;
}
const CHI1 = new Uint8Array(25);
const CHI2 = new Uint8Array(25);
for (let y = 0; y < 25; y += 5) {
  for (let x = 0; x < 5; x++) {
    CHI1[x + y] = 2 * (((x + 1) % 5) + y);
    CHI2[x + y] = 2 * (((x + 2) % 5) + y);
  }
}

function keccakF(s) {
  for (let round = 0; round < 48; round += 2) {
    // theta
    for (let x = 0; x < 10; x += 2) {
      C[x] = s[x] ^ s[x + 10] ^ s[x + 20] ^ s[x + 30] ^ s[x + 40];
      C[x + 1] = s[x + 1] ^ s[x + 11] ^ s[x + 21] ^ s[x + 31] ^ s[x + 41];
    }
    for (let x = 0; x < 5; x++) {
      const x1 = X1[x];
      const x4 = X4[x];
      const c1l = C[x1];
      const c1h = C[x1 + 1];
      const lo = C[x4] ^ ((c1l << 1) | (c1h >>> 31));
      const hi = C[x4 + 1] ^ ((c1h << 1) | (c1l >>> 31));
      const i = 2 * x;
      s[i] ^= lo;
      s[i + 1] ^= hi;
      s[i + 10] ^= lo;
      s[i + 11] ^= hi;
      s[i + 20] ^= lo;
      s[i + 21] ^= hi;
      s[i + 30] ^= lo;
      s[i + 31] ^= hi;
      s[i + 40] ^= lo;
      s[i + 41] ^= hi;
    }
    // rho + pi
    for (let i = 0; i < 25; i++) {
      let lo = s[2 * i];
      let hi = s[2 * i + 1];
      if (SW[i]) {
        const t = lo;
        lo = hi;
        hi = t;
      }
      const r = RL[i];
      const d = 2 * PI[i];
      if (r === 0) {
        B[d] = lo;
        B[d + 1] = hi;
      } else {
        B[d] = (lo << r) | (hi >>> (32 - r));
        B[d + 1] = (hi << r) | (lo >>> (32 - r));
      }
    }
    // chi
    for (let i = 0; i < 25; i++) {
      const a = 2 * i;
      const b = CHI1[i];
      const c = CHI2[i];
      s[a] = B[a] ^ (~B[b] & B[c]);
      s[a + 1] = B[a + 1] ^ (~B[b + 1] & B[c + 1]);
    }
    // iota
    s[0] ^= RC[round];
    s[1] ^= RC[round + 1];
  }
}

const RATE = 136;
const state = new Uint32Array(50);
const block = new Uint8Array(RATE);
const blockWords = new Uint32Array(block.buffer);
const LAST = new Uint8Array(RATE);
const LITTLE = new Uint8Array(new Uint32Array([1]).buffer)[0] === 1;

function absorb(bytes, off) {
  if (LITTLE) {
    block.set(bytes.subarray(off, off + RATE));
    for (let i = 0; i < RATE / 4; i++) state[i] ^= blockWords[i];
  } else {
    for (let i = 0; i < RATE / 4; i++) {
      const j = off + 4 * i;
      state[i] ^= bytes[j] | (bytes[j + 1] << 8) | (bytes[j + 2] << 16) | (bytes[j + 3] << 24);
    }
  }
  keccakF(state);
}

/** keccak256 of a Uint8Array; returns a new 32-byte Uint8Array. */
export function keccak256(bytes) {
  state.fill(0);
  let off = 0;
  for (; off + RATE <= bytes.length; off += RATE) absorb(bytes, off);
  const last = LAST;
  last.fill(0);
  last.set(bytes.subarray(off));
  last[bytes.length - off] ^= 0x01;
  last[RATE - 1] ^= 0x80;
  absorb(last, 0);
  const out = new Uint8Array(32);
  for (let i = 0; i < 8; i++) {
    const w = state[i];
    out[4 * i] = w & 0xff;
    out[4 * i + 1] = (w >>> 8) & 0xff;
    out[4 * i + 2] = (w >>> 16) & 0xff;
    out[4 * i + 3] = (w >>> 24) & 0xff;
  }
  return out;
}

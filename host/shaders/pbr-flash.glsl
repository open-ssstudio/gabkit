// Instance colour flash decode (Instance.flash, docs/3d.md "Colour flash"), shared by pbr.vert, pbr-skin.vert and pbr-vat.vert so the
// three vertex stages cannot drift. The two inputs hold r and g, then b and the amount, as pairs of 12-bit integers
// (`r << 12 | g`, `b << 12 | a`; exact in a float). Both zero decode to a zero amount. The result is rgb and amount in linear 0 to 1.
vec4 instanceFlash(float packed_rg, float packed_ba) {
#ifdef CLIP
    packed_rg = abs(packed_rg); // the sign bit is the wade flag (docs/3d.md "Wading clip")
#endif
    uint fa = uint(packed_rg);
    uint fb = uint(packed_ba);
    return vec4(float(fa >> 12u), float(fa & 4095u), float(fb >> 12u), float(fb & 4095u)) * (1.0 / 4095.0);
}

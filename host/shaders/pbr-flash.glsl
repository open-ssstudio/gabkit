// Instance colour flash decode (Instance.flash, docs/3d.md "Colour flash"), shared by pbr.vert, pbr-skin.vert and pbr-vat.vert so the
// three vertex stages cannot drift. The record's floats 22 and 23 hold r and g, then b and the amount, as 12-bit integers
// (`r << 12 | g`, `b << 12 | a`; exact in a float). Both zero (the old padding) decode to a zero amount: no flash. The result is
// rgb and the amount, 0 to 1, linear. A record that cannot carry a flash (a VAT crowd member, whose float 22 is the clip weight)
// passes 0.0 twice.
vec4 instanceFlash(float packed_rg, float packed_ba) {
#ifdef CLIP
    packed_rg = abs(packed_rg); // the sign bit is the wade flag (docs/3d.md "Wading clip")
#endif
    uint fa = uint(packed_rg);
    uint fb = uint(packed_ba);
    return vec4(float(fa >> 12u), float(fa & 4095u), float(fb >> 12u), float(fb & 4095u)) * (1.0 / 4095.0);
}

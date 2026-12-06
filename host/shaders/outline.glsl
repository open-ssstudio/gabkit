// Inverted-hull outline helper shared by outline.vert, outline-skin.vert and outline-vat.vert (docs/3d.md "Outline and
// see-through silhouette"). `pixel` is the vertex uniform's last vec4: xy the clip-space size of one logical pixel of the scene's
// viewport (2 * render scale / cropped box size), zw the cropped box in target pixels.
// The vertex moves `width` logical pixels sideways on the screen, along the screen direction of its normal, whatever its depth
// and the camera's field of view: the offset is made in clip space and scaled by w. The direction is the screen motion of the point as
// it moves along its normal, so it is right off the centre of a perspective view too. The hull is also pushed back a millimetre, or a
// ten-thousandth of its distance when that is more, along the view axis: a double sided sheet has no back faces to cull, and its hull must
// lose the depth test against the sheet itself. clip.z and clip.w are linear in the view depth, so the push is a distance and does not depend on the far plane.
// Width 0 (the silhouette pass) leaves the vertex where it is.
vec4 outlineClip(mat4 view_proj, vec3 world, vec3 world_normal, float width, vec4 pixel) {
    vec4 clip = view_proj * vec4(world, 1.0);
    if (width <= 0.0) return clip;
    vec4 nc = view_proj * vec4(world_normal, 0.0);
    // d(clip.xy / clip.w) along the normal, in pixels, so a wide viewport does not stretch the outline.
    vec2 d = (nc.xy * clip.w - clip.xy * nc.w) * pixel.zw;
    d *= inversesqrt(max(dot(d, d), 1e-20));
    float w = abs(clip.w);
    clip.xy += d * (width * pixel.xy) * w;
    float push = 1e-4 * max(w, 10.0);
    // Moving the point `push` metres away along the view axis changes clip.z by the gradient of z and clip.w by the gradient of w; the depth
    // is z / w, so keeping w and changing only z takes both (w is constant for an orthographic camera, whose gradient of w is zero).
    vec3 grad_z = vec3(view_proj[0][2], view_proj[1][2], view_proj[2][2]);
    vec3 grad_w = vec3(view_proj[0][3], view_proj[1][3], view_proj[2][3]);
    clip.z -= push * (length(grad_z) + clip.z / clip.w * length(grad_w));
    return clip;
}

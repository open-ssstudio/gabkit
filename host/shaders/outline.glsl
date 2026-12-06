// Inverted-hull outline helper shared by outline.vert, outline-skin.vert and outline-vat.vert (docs/3d.md "Outline and
// see-through silhouette"). `pixel` is the vertex uniform's last vec4: xy the clip-space size of one logical pixel of the scene's
// viewport (2 * render scale / cropped box size), zw the cropped box in target pixels.
// The vertex moves `width` logical pixels sideways on the screen, along the screen direction of its normal, whatever its depth
// and the camera's field of view: the offset is made in clip space and scaled by w, and the hull is pushed back by a ten-thousandth of its distance,
// so the surface it hides (a double sided sheet has no back faces to cull) wins the depth test. Width 0 leaves the
// vertex where it is (the silhouette pass), moved a hair toward the camera: the scene's depth is reversed (near is 1), so a bigger z is
// nearer, and the character's own surface, which this pass would otherwise tie with, fails the "less" test even when the two vertex
// stages round differently. Anything in front by more than a ten-thousandth of the distance still hides it.
vec4 outlineClip(mat4 view_proj, vec3 world, vec3 world_normal, float width, vec4 pixel) {
    vec4 clip = view_proj * vec4(world, 1.0);
    if (width <= 0.0) {
        clip.z *= 1.0 + 1e-4;
        return clip;
    }
    // The normal's direction in pixels, so a wide viewport does not stretch the outline.
    vec2 d = (view_proj * vec4(world_normal, 0.0)).xy * pixel.zw;
    d *= inversesqrt(max(dot(d, d), 1e-12));
    clip.xy += d * (width * pixel.xy) * clip.w;
    clip.z *= 1.0 - 1e-4;
    return clip;
}

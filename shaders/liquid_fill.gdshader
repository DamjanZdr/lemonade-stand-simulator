shader_type canvas_item;

// Fill clipping for the loading pitcher: the full-pitcher art is revealed
// bottom-to-top by fill_fraction, but the surface line isn't flat — two
// sine harmonics slosh it sideways over time so the liquid reads as alive.
uniform float fill_fraction = 0.0;
uniform float wave_amp = 0.014;
uniform float wave_freq = 19.0;
uniform float wave_speed = 5.0;

void fragment() {
	float surface_y = 1.0 - fill_fraction;
	float wave = sin(UV.x * wave_freq + TIME * wave_speed) * wave_amp;
	wave += sin(UV.x * wave_freq * 2.3 + TIME * wave_speed * 1.6) * wave_amp * 0.45;
	if (UV.y < surface_y + wave) {
		COLOR = vec4(0.0);
	} else {
		COLOR = texture(TEXTURE, UV);
	}
}

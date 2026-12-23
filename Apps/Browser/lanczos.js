// The same two separable six-tap passes as spLanczosHorizontal / Vertical
// in Apps/Mac/Capture/Enhancement.metal. The input is the chosen video only.
globalThis.odfLanczos = function createLanczos(canvas) {
  const gl = canvas.getContext("webgl2", {
    alpha: false, antialias: false, depth: false, stencil: false, preserveDrawingBuffer: false
  });
  if (!gl) return null;

  const program = gl.createProgram();
  function attach(kind, text) {
    const shader = gl.createShader(kind);
    gl.shaderSource(shader, text);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  attach(gl.VERTEX_SHADER, `#version 300 es
    void main() {
      vec2 corner = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
      gl_Position = vec4(corner * 2.0 - 1.0, 0.0, 1.0);
    }`);
  attach(gl.FRAGMENT_SHADER, `#version 300 es
    precision highp float;
    uniform highp sampler2D image;
    uniform bool vertical;
    uniform float scale;
    out vec4 fragment;

    float lanczos(float x) {
      if (abs(x) < 0.0001) return 1.0;
      if (abs(x) >= 3.0) return 0.0;
      float p = 3.14159265359 * x;
      return 3.0 * sin(p) * sin(p / 3.0) / (p * p);
    }

    void main() {
      ivec2 size = textureSize(image, 0);
      ivec2 dst = ivec2(gl_FragCoord.xy);
      float center = (vertical ? gl_FragCoord.y : gl_FragCoord.x) * scale - 0.5;
      int start = int(floor(center)) - 2;
      vec3 sum = vec3(0.0);
      float weights = 0.0;
      for (int i = 0; i < 6; i++) {
        int t = start + i;
        ivec2 point = vertical ? ivec2(dst.x, t) : ivec2(t, dst.y);
        float w = lanczos(center - float(t));
        sum += texelFetch(image, clamp(point, ivec2(0), size - 1), 0).rgb * w;
        weights += w;
      }
      fragment = vec4(clamp(sum / weights, 0.0, 1.0), 1.0);
    }`);
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    return null;
  }
  gl.useProgram(program);
  const scale = gl.getUniformLocation(program, "scale");
  const vertical = gl.getUniformLocation(program, "vertical");
  const framebuffer = gl.createFramebuffer();
  function texture() {
    const result = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, result);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
    return result;
  }
  const videoFrame = texture();
  const horizontal = texture();
  gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true);
  let previousHeight = 0;
  return {
    draw(video, width, height) {
      const sw = video.videoWidth, sh = video.videoHeight;
      const resize = width !== canvas.width || height !== canvas.height || previousHeight !== sh;
      if (resize) {
        canvas.width = width;
        canvas.height = height;
        previousHeight = sh;
      }
      if (gl.isContextLost() || gl.drawingBufferWidth !== width || gl.drawingBufferHeight !== height) return false;
      gl.bindFramebuffer(gl.FRAMEBUFFER, framebuffer);
      if (resize) {
        gl.bindTexture(gl.TEXTURE_2D, horizontal);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, width, sh, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
        gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, horizontal, 0);
        if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) return false;
      }
      gl.bindTexture(gl.TEXTURE_2D, videoFrame);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);
      gl.uniform1i(vertical, 0);
      gl.uniform1f(scale, sw / width);
      gl.viewport(0, 0, width, sh);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      gl.bindTexture(gl.TEXTURE_2D, horizontal);
      gl.uniform1i(vertical, 1);
      gl.uniform1f(scale, sh / height);
      gl.viewport(0, 0, width, height);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      return !resize || gl.getError() === gl.NO_ERROR;
    },
    close() {
      gl.deleteFramebuffer(framebuffer);
      gl.deleteTexture(videoFrame);
      gl.deleteTexture(horizontal);
      gl.deleteProgram(program);
      gl.getExtension("WEBGL_lose_context")?.loseContext();
    }
  };
};

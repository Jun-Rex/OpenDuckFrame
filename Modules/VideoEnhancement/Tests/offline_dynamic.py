"""Generate short, self-contained Dolby Vision and HDR10+ sources. Tools are test oracles only."""
import json
import re
import struct
import subprocess
import sys
from pathlib import Path


def run(*args, data=None):
    subprocess.run(args, input=data, check=True, stdout=subprocess.DEVNULL)


def json_file(name, value):
    Path(name).write_text(json.dumps(value))
    return name


def encode(name, frames=12, transfer='smpte2084', raw=None, size='1280x720', bframes=0):
    source = ['-f', 'lavfi', '-i', f'testsrc2=s={size}:r=24,format=yuv420p10le']
    colors = ['-vf', f'setparams=range=tv:color_primaries=bt2020:color_trc={transfer}:colorspace=bt2020nc']
    if raw is not None:
        source = ['-f', 'rawvideo', '-pixel_format', 'yuv420p10le', '-s', size, '-r', '24', '-i', '-']
        colors = ['-vf', 'setparams=range=full']
    run('ffmpeg', '-y', '-v', 'error', *source, '-frames:v', str(frames), *colors, '-c:v', 'libx265',
        '-preset', 'ultrafast', '-x265-params', f'log-level=error:lossless=1:bframes={bframes}:b-adapt=0:keyint=24',
        '-tag:v', 'hvc1', name, data=raw)


def generate(name, profile, cm='V40', frames=12, primary=2):
    trim = dict(trim_slope=2020, trim_offset=2080, trim_power=2100, trim_chroma_weight=2048,
                trim_saturation_gain=2048, ms_weight=2048)
    blocks = [dict(Level2=dict(target_max_pq=2851, **trim))]
    if cm == 'V40':
        blocks += [dict(Level8=dict(length=10, target_display_index=1, **trim)),
                   dict(Level9=dict(length=1, source_primary_index=primary)),
                   dict(Level11=dict(content_type=4, whitepoint=0, reference_mode_flag=True))]
    config = dict(cm_version=cm, default_metadata_blocks=blocks,
                  level5=dict(active_area_left_offset=4, active_area_right_offset=16,
                              active_area_top_offset=48, active_area_bottom_offset=52),
                  level6=dict(max_display_mastering_luminance=1000, min_display_mastering_luminance=50,
                              max_content_light_level=987, max_frame_average_light_level=321),
                  shots=[dict(start=i, duration=1, metadata_blocks=[dict(Level1=dict(min_pq=2, max_pq=3000+i,
                                                                                     avg_pq=1200+i))])
                         for i in range(frames)])
    run('dovi_tool', 'generate', '-j', json_file('generate.json', config), '-p', profile, '-o', name)


def dolby(base, rpu, name):
    run('dovi_tool', 'inject-rpu', '-i', base, '--rpu-in', rpu, '-o', name)


def plus(base, name, frames=12):
    scenes = []
    for i in range(frames):
        dist = dict(DistributionIndex=[1, 5, 10, 25, 50, 75, 90, 95, 99],
                    DistributionValues=[0, 6080, 92, 1, 4, 107, 726, 1784, 5843])
        values = dict(AverageRGB=263+i, LuminanceDistributions=dist, MaxScl=[7768+i, 6589, 6912])
        scenes.append(dict(BezierCurveData=dict(Anchors=[143, 298, 447, 592, 731, 864, 891, 917, 938],
                                               KneePointX=164, KneePointY=240),
                           LuminanceParameters=values, NumberOfWindows=1, TargetedSystemDisplayMaximumLuminance=400,
                           SceneFrameIndex=0, SceneId=i, SequenceFrameIndex=i))
    config = dict(JSONInfo=dict(HDR10plusProfile='B', Version='1.0'), SceneInfo=scenes,
                  SceneInfoSummary=dict(SceneFirstFrameIndex=list(range(frames)), SceneFrameNumbers=[1]*frames),
                  ToolInfo=dict(Tool='hdr10plus_tool', Version='1.7.2'))
    run('hdr10plus_tool', 'inject', '-i', base, '-j', json_file('plus.json', config), '-o', name)


def mux(stream, name, profile='', crop=False):
    options = ':fps=24' + (':dv-profile='+profile if profile else '')
    if crop:
        options += ':clap=1264,1,696,1,0,1,0,1'
    run('MP4Box', '-quiet', '-add', stream+options, '-new', name)


def annexb(movie, name):
    run('ffmpeg', '-y', '-v', 'error', '-i', movie, '-c:v', 'copy', '-bsf:v', 'hevc_mp4toannexb', name)


def extract(stream):
    run('dovi_tool', 'extract-rpu', stream, '-o', 'extracted.bin')
    return Path('extracted.bin').read_bytes().split(b'\0\0\0\1')[1:]


def metadata(name):
    run('dovi_tool', 'export', name, '-d', 'all=records.json')
    return json.loads(Path('records.json').read_text())


def messages(stream):
    run('hdr10plus_tool', 'extract', stream, '-o', 'messages.json')
    return json.loads(Path('messages.json').read_text())


def convert(stream):
    run('dovi_tool', '-m', '3', 'convert', stream, '-o', 'converted.hevc')
    return extract('converted.hevc')


def edit(rpu, offsets):
    preset = dict(zip(['left', 'right', 'top', 'bottom'], offsets), id=0)
    edits = dict(mode=0, active_area=dict(presets=[preset], edits=dict(all=0)))
    run('dovi_tool', 'editor', '-i', rpu, '-j', json_file('edit.json', edits), '-o', 'edited.bin')
    return Path('edited.bin').read_bytes().split(b'\0\0\0\1')[1:]


def gaps():
    encode('lead.hevc', frames=49, size='320x180')
    for profile in ['5', '8.1']:
        generate('lead.bin', profile, frames=49, primary=6)
        dolby('lead.hevc', 'lead.bin', 'lead-dv.hevc')
        nals = re.split(b'\x00\x00\x00?\x01', Path('lead-dv.hevc').read_bytes())[1:]
        for first in ([48, 49] if profile == '5' else [49]):
            rpus = iter(range(1, 50))
            Path('late.hevc').write_bytes(b''.join(b'\0\0\0\1'+n for n in nals if n[0] >> 1 != 62 or next(rpus) >= first))
            mux('late.hevc', f'{profile}-{first}.mp4', profile)
    encode('short.hevc', frames=36, size='320x180')
    generate('sparse.bin', '8.1', frames=36)
    plus('short.hevc', 'short-plus.hevc', frames=36)
    dolby('short-plus.hevc', 'sparse.bin', 'complete.hevc')
    result = bytearray()
    picture = -1
    for nal in re.split(b'\x00\x00\x00?\x01', Path('complete.hevc').read_bytes())[1:]:
        kind = nal[0] >> 1
        if kind == 35:
            picture += 1
        if kind == 62 and picture in [0, 5, 24, 25]:
            continue
        if kind == 39 and nal[2] == 4 and picture in [0, 5, 8, 24, 25]:
            continue
        result += b'\0\0\0\1' + nal
    assert picture == 35
    Path('sparse.hevc').write_bytes(result)
    mux('sparse.hevc', 'sparse.mp4', '8.1')
    mkv('sparse.mp4', 'sparse.mkv')


def cpu():
    encode('base.hevc')
    for cm in ['V29', 'V40']:
        for profile in ['5', '8.1', '8.4']:
            name = profile+'.bin'
            generate(name, profile, cm)
            run('./test', name, profile)
            if profile == '5':
                dolby('base.hevc', name, '5.hevc')
                if cm == 'V29':
                    mux('5.hevc', 'no9.mp4', '5')
                convert('5.hevc')
                expected = 'extracted.bin'
            else:
                expected = name
                assert Path(name+'.out').read_bytes() == Path(name).read_bytes()
            records = metadata(expected)
            assert metadata(name+'.out') == records
            assert len({r['rpu_data_crc32'] for r in records}) == 12
            dm = records[0]['vdr_dm_data']
            levels = {next(iter(b)) for k in ['cmv29_metadata', 'cmv40_metadata']
                      for b in dm.get(k, {}).get('ext_metadata_blocks', [])}
            assert {'Level1', 'Level2', 'Level5', 'Level6'} <= levels
            assert cm == 'V29' or {'Level8', 'Level9', 'Level11', 'Level254'} <= levels
            edit(expected, [0, 16, 72, 80])
            assert metadata(name+'.crop') == metadata('edited.bin')
            print(cm, profile, '12 original/converted + 12 cropped and scaled RPUs passed', flush=True)
    mux('5.hevc', '5.mp4', '5')
    run('dovi_tool', 'generate', '-p', '5', '-j', json_file('bare.json', dict(length=12)), '-o', 'bare.bin')
    dolby('base.hevc', 'bare.bin', 'bare.hevc')
    mux('bare.hevc', 'no6.mp4', '5')
    # Replace the four CMv2.9 blocks with a zero block count, then pad to a byte.
    raw = Path('8.1.bin').read_bytes().split(b'\0\0\0\1')[1].replace(b'\0\0\3', b'\0\0')
    bits = ''.join(f'{x:08b}' for x in raw)
    Path('no5.bin').write_bytes(seal(bits[:809]+'1000000'))
    assert metadata('no5.bin')[0]['vdr_dm_data']['cmv29_metadata']['num_ext_blocks'] == 0
    run('./test', 'no5.bin', '8.1')
    assert Path('no5.bin.crop').read_bytes() == Path('no5.bin').read_bytes()
    for name, _ in color_fixtures():
        run('./test', name+'.bin', '5')
        assert convert(name+'.hevc') == Path(name+'.bin.out').read_bytes().split(b'\0\0\0\1')[1:]
    gaps()
    plus('base.hevc', 'plus.hevc')
    dolby('plus.hevc', '8.1.bin', 'both.hevc')
    mux('both.hevc', 'both.mp4', '8.1')
    encode('segment.mov', frames=6, bframes=3)
    run('./test')
    annexb('recovered.mp4', 'output.hevc')
    assert extract('output.hevc') == extract('both.hevc')
    assert messages('output.hevc') == messages('both.hevc')
    print('Dynamic metadata, levels, injection, checkpoint recovery and B-frame remux passed.')


def probe(*args, error=None):
    p = subprocess.run(['./probe', *args], text=True, stdout=subprocess.PIPE)
    result = json.loads(p.stdout)
    assert p.returncode == int(error is not None) and result.get('error') == error, (args, result)
    return result


def escaped(data):
    result = bytearray()
    for byte in data:
        if byte < 4 and result.endswith(b'\0\0'):
            result.append(3)
        result.append(byte)
    return result


def seal(bits):
    assert len(bits) % 8 == 0
    rpu = int(bits, 2).to_bytes(len(bits)//8, 'big')
    crc = 0xffffffff
    for byte in rpu[1:]:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc >> 31 else 0)) & 0xffffffff
    return b'\0\0\0\1' + escaped(rpu + struct.pack('>IB', crc, 128))


def nonlinear(name):
    # The generated P5 has three first-order polynomials at bit 136, then
    # DM at bit 295, four CMv2.9 blocks and their first byte at bit 816.
    raw = Path(name).read_bytes()[4:].replace(b'\0\0\3', b'\0\0')
    bits = ''.join(f'{x:08b}' for x in raw[:-5])
    assert bits[295:300] == '11010' and bits[809:816] == '0010100'
    def fixed(value):
        return '1'+format(round(value*2**23), '023b')
    poly = '1010' + ''.join(map(fixed, [.01, .96, .02]))
    mmr = '01001' + ''.join(map(fixed, [.01, 0, .95, 0, .025, 0, 0, 0, 0, .01, 0, 0, 0, 0, 0]))
    new = bits[:136] + poly + mmr + bits[242:814]
    Path('curves.bin').write_bytes(seal(new+'0'*(-len(new) % 8)+bits[816:]))
    curves = metadata('curves.bin')[0]['rpu_data_mapping']['curves']
    assert curves[0]['poly_order_minus1'] == [1] and curves[1]['mmr_order_minus1'] == [1]


# Independent double-precision reference. Matrices are in row order.
HPE = [[3.06441879, -2.16597676, .10155818], [-.65612108, 1.78554118, -.12943749],
       [.01736321, -.04725154, 1.03004253]]
IPT = [[v/8192 for v in row] for row in [[8192, 799, 1681], [8192, -933, 1091], [8192, 267, -5545]]]
CROSS = [[(17081 if i == j else -349)/16384 for j in range(3)] for i in range(3)]


def mul(matrix, vector):
    return [sum(a*b for a, b in zip(row, vector)) for row in matrix]


def inverse(matrix, vector):
    a = [row+[v] for row, v in zip(matrix, vector)]
    for i in range(3):
        a[i] = [x/a[i][i] for x in a[i]]
        for j in range(3):
            if i != j:
                a[j] = [x-a[j][i]*y for x, y in zip(a[j], a[i])]
    return [row[-1] for row in a]


def pq(linear):
    p = max(linear, 0)**(2610/16384)
    return ((3424/4096+2413/128*p)/(1+2392/128*p))**(2523/32)


def linear(code):
    p = max(0, min(code, 1))**(32/2523)
    return (max(0, p-3424/4096)/(2413/128-2392/128*p))**(16384/2610)


def ipt_codes(rgb):
    lms = inverse(CROSS, inverse(HPE, list(map(linear, rgb))))
    ipt = inverse(IPT, list(map(pq, lms)))
    codes = [round(1023*(x+offset)) for x, offset in zip(ipt, [0, .5, .5])]
    assert all(0 <= x <= 1023 for x in codes)
    return codes


def yuv(rgb):
    r, g, b = rgb
    y = .2627*r + .678*g + .0593*b
    return [round(64+876*y), round(512+448*(b-y)/.9407), round(512+448*(r-y)/.7373)]


def reference(codes, curved):
    i, p, t = [c/1023 for c in codes]
    if curved:
        i, p = .01+.96*i+.02*i*i, .01+.95*p+.025*i*p+.01*p*p
    lms = list(map(linear, mul(IPT, [i, p-.5, t-.5])))
    return yuv(list(map(pq, mul(HPE, mul(CROSS, lms)))))


def color_fixtures():
    colors = [[.12]*3, [.32,.28,.24], [.43,.5,.45], [.57,.55,.65], [.68,.61,.62], [.75]*3]
    codes = list(map(ipt_codes, colors))
    raw = b''.join(b''.join(struct.pack('<H', v[c])*(160//scale) for v in codes)*(540//scale)
                   for c, scale in enumerate([1, 2, 2]))
    encode('ipt.hevc', 1, raw=raw, size='960x540')
    generate('identity.bin', '5', frames=1)
    nonlinear('identity.bin')
    for name in ['identity', 'curves']:
        dolby('ipt.hevc', name+'.bin', name+'.hevc')
        mux(name+'.hevc', name+'.mp4', '5')
        expected = [reference(c, name == 'curves') for c in codes]
        if name == 'identity':
            target = list(map(yuv, colors))
            assert all(abs(x-y) <= 2 for a, b in zip(expected, target) for x, y in zip(a, b)), (expected, target)
            expected = target
        yield name, expected


def color():
    for name, expected in color_fixtures():
        actual = probe('--decode-hdr', name+'.mp4')['pictures'][0]['patches']
        assert len(actual) == 6
        for a, b in zip(actual, expected):
            assert len(a) == 3 and all(abs(x-y) <= 2 for x, y in zip(a, b)), (name, a, b)
        print(name, 'P5 Metal conversion passed (6 patches, 3 channels, <= 2 codes).')


def mkv(source, name):
    run('ffmpeg', '-y', '-v', 'error', '-i', source, '-strict', 'unofficial', '-c', 'copy', name)


def export_fixtures():
    # A moving, full-range IPT-PQ-c2 bar against a neutral background.
    a, b = ipt_codes([.32]*3), ipt_codes([.68, .61, .62])
    raw = bytearray()
    for i in range(12):
        for c, scale in enumerate([1, 2, 2]):
            bar = 128//scale
            x = (128+64*i)//scale
            left, right = struct.pack('<H', a[c]), struct.pack('<H', b[c])
            raw += (left*x + right*bar + left*(1280//scale-x-bar))*(720//scale)
    encode('full.hevc', raw=raw)
    encode('base.hevc')
    encode('hlg.hevc', transfer='arib-std-b67')
    for profile in ['5', '8.1', '8.4']:
        generate(profile+'.bin', profile)
        base = {'5': 'full.hevc', '8.1': 'base.hevc', '8.4': 'hlg.hevc'}[profile]
        dolby(base, profile+'.bin', profile+'.hevc')
        mux(profile+'.hevc', profile+'.mp4', profile)
    plus('base.hevc', 'plus.hevc')
    mux('plus.hevc', 'plus.mp4')
    dolby('plus.hevc', '8.1.bin', 'both.hevc')
    mux('both.hevc', 'both.mp4', '8.1')
    mux('8.1.hevc', 'crop.mp4', '8.1', True)
    mkv('both.mp4', 'both.mkv')
    mkv('8.4.mp4', '8.4.mkv')
    run('ffmpeg', '-y', '-v', 'error', '-stream_loop', '9', '-i', 'both.mp4', '-strict', 'unofficial',
        '-c:v', 'copy', '-tag:v', 'hvc1', 'long.mp4')
    for source, name in [('plus.mp4', 'joined.mov'), ('5.mp4', 'joined5.mov')]:
        run('./join', source, name, '0', '0.25', '0.125', '0.375')
    info = probe('--info', 'joined.mov')
    assert info['hdr10_plus'] and info['drops_dynamic_metadata'], info
    probe('--info', 'joined5.mov', error=15)


def verify_output(path, profile, rpus, hdr, count):
    info = probe('--info', path)
    assert info['dolby_vision'] == profile and info['hdr10_plus'] == bool(hdr), info
    assert info['dynamic_range'] == ('hlg' if profile == '8.4' else 'hdr10')
    assert abs(info['fps']-60) < .001
    stream = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v:0',
                        '-show_streams', '-count_frames', '-of', 'json', path]))['streams'][0]
    assert int(stream['nb_read_frames']) == count, (path, stream)
    if path.endswith('.mov'):
        assert stream['codec_name'] == 'prores'
        return
    assert stream['codec_tag_string'] == 'hvc1'
    annexb(path, 'check.hevc')
    indices = [min((2*i+2)//5, count*2//5-1) for i in range(count)]
    if rpus:
        actual = extract('check.hevc')
        assert len(actual) == count
        for i, frame in enumerate(indices):
            assert actual[i] == rpus[frame], (path, 'RPU', i, frame)
    if hdr:
        def content(scene):
            return {k: v for k, v in scene.items() if k not in ['SequenceFrameIndex', 'SceneId', 'SceneFrameIndex']}
        actual = messages('check.hevc')['SceneInfo']
        assert len(actual) == count
        for i, frame in enumerate(indices):
            assert content(actual[i]) == content(hdr[frame]), (path, 'HDR10+', i, frame)


def exports():
    export_fixtures()
    p5 = convert('5.hevc')
    p81, p84 = extract('8.1.hevc'), extract('8.4.hevc')
    hdr = messages('plus.hevc')['SceneInfo']
    for source, name, profile, rpu, plus_data, options in [
        ('5.mp4', 'p5', '8.1', p5, [], []),
        ('8.1.mp4', 'p81', '8.1', p81, [], []),
        ('8.4.mkv', 'p84', '8.4', p84, [], []),
        ('plus.mp4', 'hdr', '', [], hdr, []),
        ('both.mkv', 'both', '8.1', p81, hdr, []),
        ('8.1.mp4', 'up', '8.1', edit('8.1.bin', [8, 32, 96, 104]), [], ['--height', '1440']),
        ('crop.mp4', 'crop', '8.1', edit('8.1.bin', [0, 8, 36, 40]), [], []),
        ('long.mp4', 'resume', '8.1', p81*10, hdr*10, []),
        ('both.mp4', 'prores', '', [], [], ['--codec', 'prores']),
        ('joined.mov', 'joined', '', [], [], []),
    ]:
        path = name+'-out'+('.mov' if name == 'prores' else '.mp4')
        args = ['--in', source, '--out', path, '--fps', '60', '--keep-progress', *options]
        stopped = 0
        if name == 'resume':
            stopped = probe(*args, '--suspend-at', '0.12', error=12)['output_frames']
            assert 0 < stopped < 300 and not Path(path).exists()
        stats = probe(*args)
        count = 300 if name == 'resume' else 30
        assert stopped+stats['output_frames'] == count and stats['generated_frames'] > 0, stats
        assert stats['dropped_dynamic_metadata'] == (name in ['prores', 'joined']), stats
        verify_output(path, profile, rpu, plus_data, count)
        print(name, count, 'pictures passed', flush=True)


if __name__ == '__main__':
    for mode, test in [('--cpu', cpu), ('--color', color), ('--export', exports)]:
        if len(sys.argv) == 1 or sys.argv[1] == mode:
            test()

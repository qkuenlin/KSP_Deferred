// Unity built-in shader source. Copyright (c) 2016 Unity Technologies. MIT license (see license.txt)
//
// Modified to make depth masks work in LDR. In LDR stencil is used to check for non-background objects,
// if a depthMask is on an IVA window it will write to the non-background bit which Unity doesn't give
// control over (only a few stencil bits are actually exposed) messing up the background.
// To get around this,check using the unused two-bit alpha channel of the emission buffer in LDR.
// Emission alpha gets initialized to 0.0 but overriden to 1.0 by any "normal" shader (but not depthMask)

Shader "Deferred/Internal-DeferredShading" {
Properties {
    _LightTexture0 ("", any) = "" {}
    _LightTextureB0 ("", 2D) = "" {}
    _ShadowMapTexture ("", any) = "" {}
    _SrcBlend ("", Float) = 1
    _DstBlend ("", Float) = 1
}
SubShader {

// Pass 1: Lighting pass
//  LDR case - Lighting encoded into a subtractive ARGB8 buffer
//  HDR case - Lighting additively blended into floating point buffer
Pass {
    ZWrite Off
    Blend [_SrcBlend] [_DstBlend]

    ColorMask RGB // Do not overwrite emission alpha channel flagging actual surfaces

CGPROGRAM
#pragma target 3.0
#pragma vertex vert_deferred
#pragma fragment frag
#pragma multi_compile_lightpass
#pragma multi_compile ___ UNITY_HDR_ON

#pragma exclude_renderers nomrt

#include "UnityCG.cginc"
#include "UnityDeferredLibrary.cginc"
#include "UnityPBSLighting.cginc"
#include "UnityStandardUtils.cginc"
#include "UnityGBuffer.cginc"
#include "UnityStandardBRDF.cginc"
#include "../IsNan.cginc"
#include "../SSR/HiZTracing.cginc"

sampler2D _CameraGBufferTexture0;
sampler2D _CameraGBufferTexture1;
sampler2D _CameraGBufferTexture2;

float4x4 CustomViewMatrix;

float4x4 CustomProjMatrix;

float bayer4x4(float2 pixel)
{
    int x = (int)pixel.x % 4;
    int y = (int)pixel.y % 4;
    int index = x + y * 4;

    float dither[16] = {
        0,  8,  2, 10,
        12, 4, 14, 6,
        3, 11, 1,  9,
        15, 7, 13, 5
    };

    return dither[index] / 16.0;
}

float ContactShadow(float2 uv, UnityLight light)
{
    const float MAX_DEPTH = 100.f;
    const float FADE = 25.f;

    float zdepth = SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, uv);
    float depth = LinearEyeDepth(zdepth);
    if(depth > 100)
        return 1;

    float3 worldPos = getPreciseWorldPosFromDepth(uv, zdepth);

    float3 startPos = mul(CustomViewMatrix, float4(worldPos, 1));
    float4 startClipPos = mul(CustomProjMatrix, float4(startPos.xyz, 1));
    float3 startScreenPos = startClipPos.xyz / startClipPos.w;

    float distance = 0.5f;

#if defined (SPOT) || defined (POINT) || defined (POINT_COOKIE)
    distance = min(distance, length(startPos - _LightPos.xyz));
#endif

    float3 endPos = mul(CustomViewMatrix, float4(worldPos + light.dir * distance, 1)).xyz;
    float4 endClipPos = mul(CustomProjMatrix, float4(endPos.xyz, 1));
    float3 endScreenPos = endClipPos.xyz / endClipPos.w;

    float noise = bayer4x4(uv * _ScreenParams.xy + 16*_Time.y);

    float shadow = 1.f;
    const uint STEPS = 16;
    float3 step = (endScreenPos - startScreenPos) / STEPS;

    float3 rayPos = startScreenPos + step * (0.15 + noise);

    for(int k=0; k<STEPS; k++)
    {
        if (rayPos.x < 0 || rayPos.x > 1 || rayPos.y < 0 || rayPos.y > 1 || rayPos.z >= 1)
        {
            break;
        }

        float sceneDepth = LinearEyeDepth(SAMPLE_DEPTH_TEXTURE(_CameraDepthTexture, rayPos.xy));
        float linearDepth = LinearEyeDepth(rayPos.z);

        if(sceneDepth + 0.002 < linearDepth)
        {
            if(linearDepth < sceneDepth + 0.1)
                shadow *= (k / STEPS);
        }

        rayPos += step;
    }

    // default shadows seem to be at 0.5, not 0;
    shadow = lerp(0.5, 1, shadow);

    float weight = saturate((depth - (MAX_DEPTH - FADE)) / (FADE));

    return lerp(shadow, 1,  weight);
}

half4 CalculateLight (unity_v2f_deferred i)
{
    float3 wpos;
    float2 uv;
    float atten, fadeDist;
    UnityLight light;
    UNITY_INITIALIZE_OUTPUT(UnityLight, light);

    #if defined(DIRECTIONAL)
        // Disable fading shadows on the main light so that we can inject cloud shadows and eclipses into the lighting all the way to the horizon
        unity_ShadowFadeCenterAndType = float4(1e10, 1e10, 1e10, -1);
    #endif

    UnityDeferredCalculateLightParams (i, wpos, uv, light.dir, atten, fadeDist);

    atten = min(atten, ContactShadow(i.uv.xy, light));

    light.color = _LightColor.rgb * atten;

    // unpack Gbuffer
    half4 gbuffer0 = tex2D (_CameraGBufferTexture0, uv);
    half4 gbuffer1 = tex2D (_CameraGBufferTexture1, uv);
    half4 gbuffer2 = tex2D (_CameraGBufferTexture2, uv);
    UnityStandardData data = UnityStandardDataFromGbuffer(gbuffer0, gbuffer1, gbuffer2);

    float3 eyeVec = normalize(wpos-_WorldSpaceCameraPos);
    half oneMinusReflectivity = 1 - SpecularStrength(data.specularColor.rgb);

    UnityIndirect ind;
    UNITY_INITIALIZE_OUTPUT(UnityIndirect, ind);
    ind.diffuse = 0;
    ind.specular = 0;

    half4 res = UNITY_BRDF_PBS (data.diffuseColor, data.specularColor, oneMinusReflectivity, data.smoothness, data.normalWorld, -eyeVec, light, ind);

    res = IsNanFloat4(res) ? 0.0.xxxx : res;

    return res;
}

#ifdef UNITY_HDR_ON
half4
#else
fixed4
#endif
frag (unity_v2f_deferred i) : SV_Target
{
    half4 c = CalculateLight(i);
    #ifdef UNITY_HDR_ON
    return c;
    #else
    return exp2(-c);
    #endif
}

ENDCG
}


// Pass 2: Final decode pass.
// Used only with HDR off, to decode the logarithmic buffer into the main RT
Pass {
    ZTest Always Cull Off ZWrite Off

    Stencil {
        ref [_StencilNonBackground]
        readmask [_StencilNonBackground]
        // Normally just comp would be sufficient, but there's a bug and only front face stencil state is set (case 583207)
        compback equal
        compfront equal
    }
    

CGPROGRAM
#pragma target 3.0
#pragma vertex vert
#pragma fragment frag
#pragma exclude_renderers nomrt

#include "UnityCG.cginc"

sampler2D _LightBuffer;
struct v2f {
    float4 vertex : SV_POSITION;
    float2 texcoord : TEXCOORD0;
};

v2f vert (float4 vertex : POSITION, float2 texcoord : TEXCOORD0)
{
    v2f o;
    o.vertex = UnityObjectToClipPos(vertex);
    o.texcoord = texcoord.xy;
#ifdef UNITY_SINGLE_PASS_STEREO
    o.texcoord = TransformStereoScreenSpaceTex(o.texcoord, 1.0f);
#endif
    return o;
}

fixed4 frag (v2f i) : SV_Target
{
    float4 encodedLight = tex2D(_LightBuffer, i.texcoord);

    if (encodedLight.a == 0.0)  // Identify depthMasks only since we can't rely on stencil
        discard;

    return float4(-log2(encodedLight.rgb), 0.0);
}
ENDCG
}

}
Fallback Off
}

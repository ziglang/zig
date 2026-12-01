const builtin = @import("builtin");
const std = @import("../std.zig");

pub fn read(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    switch (T) {
        u32, i32 => {},
        f32 => if (builtin.target.os.tag != .opencl) {
            @compileError("floating point image coordinates only supported by OpenCL");
        },
        else => @compileError("expected one of u32, i32 and f32 types. Found '" ++ @typeName(T) ++ "'"),
    }

    const Image = switch (@typeInfo(@TypeOf(image))) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected a pointer to SPIR-V image type, found '" ++ @typeName(@TypeOf(image)) ++ "'"),
    };
    const image_info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .image => |info| info,
            else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
    };

    switch (image_info.usage) {
        .unknown, .storage => {},
        else => @compileError("SPIR-V image must have unknown or storage usage"),
    }
    requireFormat(image_info, .read);
    if (image_info.multisampled) @compileError("reading a multisampled image requires a sample index");
    if (image_info.access == .write_only) @compileError("cannot read a write-only image");

    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded_image = OpLoad %Image %image
        \\%ret          = OpImageRead %Result %loaded_image %coordinate
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
    );
}

pub fn write(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
    texel: @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))),
) void {
    switch (T) {
        u32, i32 => {},
        f32 => if (builtin.target.os.tag != .opencl) @compileError("floating point image coordinates only supported by OpenCL"),
        else => @compileError("expected one of u32, i32 and f32 types. Found '" ++ @typeName(T) ++ "'"),
    }

    const Image = switch (@typeInfo(@TypeOf(image))) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected a pointer to SPIR-V image type, found '" ++ @typeName(@TypeOf(image)) ++ "'"),
    };
    const image_info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .image => |info| info,
            else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
    };

    switch (image_info.usage) {
        .unknown, .storage => {},
        else => @compileError("SPIR-V image must have unknown or storage usage"),
    }
    if (image_info.multisampled) @compileError("writing a multisampled image requires a sample index");
    if (image_info.access == .read_only) @compileError("cannot write to a read-only image");
    requireFormat(image_info, .write);

    return asm volatile (
        \\%loaded_image = OpLoad %Image %image
        \\                OpImageWrite %loaded_image %coordinate %texel
        :
        : [Image] "t" (Image),
          [image] "" (image),
          [coordinate] "" (coordinate),
          [texel] "" (texel),
    );
}

fn MipmappedImageInfo(Pointer: type) std.lang.Type.Spirv.Image {
    const Image = switch (@typeInfo(Pointer)) {
        .pointer => |pointer| img: {
            if (pointer.size == .one) break :img pointer.child;
            @compileError("expected a single-item pointer to a SPIR-V image");
        },
        else => @compileError("expected a pointer to a SPIR-V image"),
    };
    const info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .image => |image| image,
            else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
    };
    if (info.usage != .sampled or info.multisampled) {
        @compileError("expected a non-multisampled SPIR-V image with sampled usage");
    }
    return info;
}

pub fn fetch(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
    lod: u32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    if (T != u32 and T != i32) @compileError("expected u32 or i32 image coordinates, found '" ++ @typeName(T) ++ "'");
    const info = MipmappedImageInfo(@TypeOf(image));
    if (info.dim == .cube) @compileError("cannot fetch a texel from a cube image");

    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded_image = OpLoad %Image %image
        \\%ret = OpImageFetch %Result %loaded_image %coordinate Lod %lod
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [lod] "" (lod),
    );
}

pub fn readSample(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
    sample_index: u32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    if (T != i32 and T != u32) @compileError("expected i32 or u32 coordinates");

    const Image = std.meta.Child(@TypeOf(image));
    const info = @typeInfo(Image).spirv.image;
    if (!info.multisampled or info.usage != .storage) {
        @compileError("expected a multisampled image with storage usage");
    }
    if (comptime builtin.target.os.tag == .vulkan and !builtin.cpu.has(.spirv, .storage_image_multisample)) {
        @compileError("multisampled storage images require the 'storage_image_multisample' target feature");
    }
    if (info.access == .write_only) @compileError("cannot read a write-only image");
    requireFormat(info, .read);

    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageRead %Result %loaded %coordinate Sample %sample
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [coordinate] "" (coordinate),
          [sample] "" (sample_index),
          [Result] "t" (Result),
    );
}

pub fn writeSample(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
    sample_index: u32,
    texel: @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))),
) void {
    if (T != i32 and T != u32) @compileError("expected i32 or u32 coordinates");

    const Image = std.meta.Child(@TypeOf(image));
    const info = @typeInfo(Image).spirv.image;
    if (!info.multisampled or info.usage != .storage) {
        @compileError("expected a multisampled image with storage usage");
    }
    if (comptime builtin.target.os.tag == .vulkan and !builtin.cpu.has(.spirv, .storage_image_multisample)) {
        @compileError("multisampled storage images require the 'storage_image_multisample' target feature");
    }
    if (info.access == .read_only) {
        @compileError("cannot write to a read-only image");
    }
    requireFormat(info, .write);

    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\OpImageWrite %loaded %coordinate %texel Sample %sample
        :
        : [Image] "t" (Image),
          [image] "" (image),
          [coordinate] "" (coordinate),
          [sample] "" (sample_index),
          [texel] "" (texel),
    );
}

pub fn fetchSample(
    image: anytype,
    T: type,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), T),
    sample_index: u32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    if (T != i32 and T != u32) @compileError("expected i32 or u32 coordinates");

    const Image = std.meta.Child(@TypeOf(image));
    const info = @typeInfo(Image).spirv.image;
    if (!info.multisampled or info.usage != .sampled) {
        @compileError("expected a multisampled image with sampled usage");
    }

    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageFetch %Result %loaded %coordinate Sample %sample
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [coordinate] "" (coordinate),
          [sample] "" (sample_index),
          [Result] "t" (Result),
    );
}

fn SampledImageInfo(Pointer: type) std.lang.Type.Spirv.Image {
    const SampledImage = std.meta.Child(Pointer);
    const info = @typeInfo(@typeInfo(SampledImage).spirv.sampled_image).spirv.image;
    if (info.multisampled) @compileError("cannot sample a multisampled image");
    return info;
}

fn SamplingCoordinate(SampledImage: type, Element: type) type {
    return switch (@typeInfo(@typeInfo(SampledImage).spirv.sampled_image).spirv.image.dim) {
        .@"1d" => Element,
        .@"2d" => @Vector(2, Element),
        .@"3d", .cube => @Vector(3, Element),
    };
}

pub fn sampleOffset(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    comptime offset: SamplingCoordinate(std.meta.Child(@TypeOf(image)), i32),
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    const info = SampledImageInfo(@TypeOf(image));
    if (info.dim == .cube) @compileError("cannot offset a cube image sample");
    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleImplicitLod %Result %loaded %coordinate ConstOffset %offset
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [offset] "" (offset),
    );
}

pub fn sampleMinLod(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    min_lod: f32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    if (comptime !builtin.cpu.has(.spirv, .min_lod)) {
        @compileError("sampleMinLod requires the 'min_lod' target feature");
    }
    _ = SampledImageInfo(@TypeOf(image));

    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleImplicitLod %Result %loaded %coordinate MinLod %min_lod
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [min_lod] "" (min_lod),
    );
}

pub fn sample(
    sampled_image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(sampled_image)), f32),
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(sampled_image)))) {
    const SampledImage = switch (@typeInfo(@TypeOf(sampled_image))) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected a pointer to SPIR-V sampled image type, found '" ++ @typeName(@TypeOf(sampled_image)) ++ "'"),
    };
    const Result = @Vector(4, ImageSampledType(SampledImage));

    const image_info = switch (@typeInfo(SampledImage)) {
        .spirv => |spirv| switch (spirv) {
            .sampled_image => |sampled_image_info| @typeInfo(sampled_image_info).spirv.image,
            else => @compileError("expected SPIR-V sampled image type, found '" ++ @typeName(SampledImage) ++ "'"),
        },
        else => @compileError("expected SPIR-V sampled image type, found '" ++ @typeName(SampledImage) ++ "'"),
    };
    if (image_info.multisampled) {
        @compileError("can not implicitly sample a sampled image that was multisampled");
    }

    return asm volatile (
        \\%loaded_sampler = OpLoad %SampledImage %sampled_image
        \\%ret            = OpImageSampleImplicitLod %Result %loaded_sampler %coordinate
        : [ret] "" (-> Result),
        : [SampledImage] "t" (SampledImage),
          [sampled_image] "" (sampled_image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
    );
}

pub fn sampleBias(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    bias: f32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    _ = comptime SampledImageInfo(@TypeOf(image));
    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleImplicitLod %Result %loaded %coordinate Bias %bias
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [bias] "" (bias),
    );
}

pub fn sampleLod(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    lod: f32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    _ = comptime SampledImageInfo(@TypeOf(image));
    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleExplicitLod %Result %loaded %coordinate Lod %lod
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [lod] "" (lod),
    );
}

pub fn sampleGrad(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    ddx: SamplingCoordinate(std.meta.Child(@TypeOf(image)), f32),
    ddy: SamplingCoordinate(std.meta.Child(@TypeOf(image)), f32),
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    _ = comptime SampledImageInfo(@TypeOf(image));
    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleExplicitLod %Result %loaded %coordinate Grad %ddx %ddy
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [ddx] "" (ddx),
          [ddy] "" (ddy),
    );
}

pub fn sampleDref(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    reference: f32,
) ImageSampledType(std.meta.Child(@TypeOf(image))) {
    const info = SampledImageInfo(@TypeOf(image));
    if (info.depth == .not_depth) @compileError("expected a depth image");

    const Image = std.meta.Child(@TypeOf(image));
    const Result = ImageSampledType(Image);
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleDrefImplicitLod %Result %loaded %coordinate %reference
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [reference] "" (reference),
    );
}

pub fn sampleDrefLod(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    reference: f32,
    lod: f32,
) ImageSampledType(std.meta.Child(@TypeOf(image))) {
    const info = SampledImageInfo(@TypeOf(image));
    if (info.depth == .not_depth) @compileError("expected a depth image");

    const Image = std.meta.Child(@TypeOf(image));
    const Result = ImageSampledType(Image);
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageSampleDrefExplicitLod %Result %loaded %coordinate %reference Lod %lod
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [reference] "" (reference),
          [lod] "" (lod),
    );
}

pub fn gather(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    comptime component: u32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    const info = SampledImageInfo(@TypeOf(image));
    if (info.dim != .@"2d" and info.dim != .cube) @compileError("expected a 2D or cube image");
    if (component > 3) @compileError("expected a component index from 0 to 3");

    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageGather %Result %loaded %coordinate %component
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [component] "" (component),
    );
}

pub fn drefGather(
    image: anytype,
    coordinate: ImageCoordinate(std.meta.Child(@TypeOf(image)), f32),
    reference: f32,
) @Vector(4, ImageSampledType(std.meta.Child(@TypeOf(image)))) {
    const info = SampledImageInfo(@TypeOf(image));
    if (info.dim != .@"2d" and info.dim != .cube) @compileError("expected a 2D or cube image");
    if (info.depth == .not_depth) @compileError("expected a depth image");

    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(4, ImageSampledType(Image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageDrefGather %Result %loaded %coordinate %reference
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
          [reference] "" (reference),
    );
}

pub fn queryLod(
    image: anytype,
    coordinate: SamplingCoordinate(std.meta.Child(@TypeOf(image)), f32),
) @Vector(2, f32) {
    requireImageQuery();
    _ = comptime SampledImageInfo(@TypeOf(image));
    const Image = std.meta.Child(@TypeOf(image));
    const Result = @Vector(2, f32);
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageQueryLod %Result %loaded %coordinate
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [coordinate] "" (coordinate),
    );
}

pub fn queryLevels(image: anytype) u32 {
    requireImageQuery();
    const Image = std.meta.Child(@TypeOf(image));
    _ = comptime MipmappedImageInfo(@TypeOf(image));
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageQueryLevels %u32 %loaded
        : [ret] "" (-> u32),
        : [Image] "t" (Image),
          [image] "" (image),
          [u32] "t" (u32),
    );
}

pub fn querySamples(image: anytype) u32 {
    requireImageQuery();
    const Image = std.meta.Child(@TypeOf(image));
    if (!@typeInfo(Image).spirv.image.multisampled) @compileError("expected a multisampled image");
    return asm volatile (
        \\%loaded = OpLoad %Image %image
        \\%ret = OpImageQuerySamples %u32 %loaded
        : [ret] "" (-> u32),
        : [Image] "t" (Image),
          [image] "" (image),
          [u32] "t" (u32),
    );
}

pub fn querySize(image: anytype) ImageSize(std.meta.Child(@TypeOf(image))) {
    requireImageQuery();

    const Image = switch (@typeInfo(@TypeOf(image))) {
        .pointer => |pointer| pointer.child,
        else => @compileError("expected a pointer to SPIR-V image type, found '" ++ @typeName(@TypeOf(image)) ++ "'"),
    };
    const Result = ImageSize(Image);

    const image_info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .image => |info| info,
            else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image type, found '" ++ @typeName(Image) ++ "'"),
    };
    if (!image_info.multisampled and image_info.usage != .unknown and image_info.usage != .storage) {
        @compileError("SPIR-V image must be either be multisampled or have an unknown or storage usage");
    }

    return asm volatile (
        \\%loaded_image = OpLoad %Image %image
        \\%ret          = OpImageQuerySize %Result %loaded_image
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
    );
}

fn ImageSize(Image: type) type {
    const info = @typeInfo(Image).spirv.image;
    const dimensions: u8 = switch (info.dim) {
        .@"1d" => 1,
        .@"2d", .cube => 2,
        .@"3d" => 3,
    };
    const components = dimensions + @as(u8, @intFromBool(info.arrayed));
    return if (components == 1) u32 else @Vector(components, u32);
}

pub fn querySizeLod(image: anytype, lod: u32) ImageSize(std.meta.Child(@TypeOf(image))) {
    requireImageQuery();
    _ = comptime MipmappedImageInfo(@TypeOf(image));
    const Image = std.meta.Child(@TypeOf(image));
    const Result = ImageSize(std.meta.Child(@TypeOf(image)));
    return asm volatile (
        \\%loaded_image = OpLoad %Image %image
        \\%ret = OpImageQuerySizeLod %Result %loaded_image %lod
        : [ret] "" (-> Result),
        : [Image] "t" (Image),
          [image] "" (image),
          [Result] "t" (Result),
          [lod] "" (lod),
    );
}

fn ImageCoordinate(Image: type, Element: type) type {
    const image_info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .sampled_image => |sampled_image| @typeInfo(sampled_image).spirv.image,
            .image => |image| image,
            else => @compileError("expected SPIR-V image or sampled image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image or sampled image type, found '" ++ @typeName(Image) ++ "'"),
    };
    const dim = switch (image_info.dim) {
        .@"1d" => 1 + @as(u8, @intFromBool(image_info.arrayed)),
        .@"2d" => 2 + @as(u8, @intFromBool(image_info.arrayed)),
        .@"3d", .cube => 3 + @as(u8, @intFromBool(image_info.arrayed)),
    };
    if (dim == 1) return Element else return @Vector(dim, Element);
}

fn ImageSampledType(Image: type) type {
    const image_info = switch (@typeInfo(Image)) {
        .spirv => |spirv| switch (spirv) {
            .sampled_image => |sampled_image| @typeInfo(sampled_image).spirv.image,
            .image => |image| image,
            else => @compileError("expected SPIR-V image or sampled image type, found '" ++ @typeName(Image) ++ "'"),
        },
        else => @compileError("expected SPIR-V image or sampled image type, found '" ++ @typeName(Image) ++ "'"),
    };
    return switch (image_info.usage) {
        inline else => |usage| usage,
    };
}

fn requireFormat(comptime info: std.lang.Type.Spirv.Image, comptime mode: enum { read, write }) void {
    if (builtin.target.os.tag != .vulkan or info.format != .unknown) return;
    const feature: std.Target.spirv.Feature = switch (mode) {
        .read => .storage_image_read_without_format,
        .write => .storage_image_write_without_format,
    };
    if (!builtin.cpu.has(.spirv, feature)) {
        @compileError("images with unknown format require the '" ++ @tagName(feature) ++ "' target feature");
    }
}

fn requireImageQuery() void {
    if (comptime builtin.target.os.tag != .opencl and !builtin.cpu.has(.spirv, .image_query)) {
        @compileError("image queries require the 'image_query' target feature");
    }
}

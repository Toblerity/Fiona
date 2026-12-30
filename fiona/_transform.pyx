# distutils: language = c++
#
# Coordinate and geometry transformations.

include "gdal.pxi"

import logging
import warnings
from collections import UserDict

from fiona cimport _cpl, _csl, _geometry
from fiona._env import get_gdal_version_tuple
from fiona.compat import DICT_TYPES
from fiona.crs cimport CRS, OGRSpatialReferenceH, osr_set_traditional_axis_mapping_strategy
from fiona.errors import TransformError
from fiona.model import Geometry


cdef extern from "ogr_geometry.h" nogil:

    cdef cppclass OGRGeometry:
        pass

    cdef cppclass OGRGeometryFactory:
        void * transformWithOptions(void *geom, void *ct, char **options)


cdef extern from "ogr_spatialref.h":

    cdef cppclass OGRCoordinateTransformation:
        pass


log = logging.getLogger(__name__)
class NullHandler(logging.Handler):
    def emit(self, record):
        pass
log.addHandler(NullHandler())


def _transform(src, dst, xs, ys):
    """Create a transformer and use it.

    Parameters
    ----------
    src : CRS
        The CRS, with epoch, possibly, of the input coordinates.
    dst : CRS
        The CRS to transform to.
    xs : list[float]
        Input x coordinates.
    ys : list[float]
        Input y coordinates.

    """
    cdef double *x
    cdef double *y
    cdef OGRCoordinateTransformationH transform
    cdef int i

    assert len(xs) == len(ys)

    n = len(xs)
    x = <double *>_cpl.CPLMalloc(n*sizeof(double))
    y = <double *>_cpl.CPLMalloc(n*sizeof(double))

    for i in range(n):
        x[i] = xs[i]
        y[i] = ys[i]

    transform = OCTNewCoordinateTransformation(
        <OGRSpatialReferenceH>((<CRS>src)._osr),
        <OGRSpatialReferenceH>((<CRS>dst)._osr)
    )
    res = OCTTransform(transform, n, x, y, NULL)

    res_xs = [0]*n
    res_ys = [0]*n

    for i in range(n):
        res_xs[i] = x[i]
        res_ys[i] = y[i]

    _cpl.CPLFree(x)
    _cpl.CPLFree(y)


    # GDAL caches the transform on delete, and 
    # has bug in versions <= 3.13.4. Coordinate epochs
    # were not considered in forming cache keys.
    # 
    # To work around, let's not destroy the transform
    # if its CRS have coordinate epochs attached.
    # We trade a memory leak for a reliable cache.
    if get_gdal_version_tuple() <= (3, 14, 3) and (src.get_coord_epoch() or dst.get_coord_epoch()):
        pass
    else:
        OCTDestroyCoordinateTransformation(transform)

    return res_xs, res_ys


cdef object _transform_single_geom(
    object single_geom,
    OGRGeometryFactory *factory,
    void *transform,
    char **options,
):
    """Transform a single geometry."""
    cdef void *src_ogr_geom = NULL
    cdef void *dst_ogr_geom = NULL

    src_ogr_geom = _geometry.OGRGeomBuilder().build(single_geom)
    dst_ogr_geom = factory.transformWithOptions(
                    <const OGRGeometry *>src_ogr_geom,
                    <OGRCoordinateTransformation *>transform,
                    options)

    if dst_ogr_geom == NULL and CPLGetConfigOption("OGR_ENABLE_PARTIAL_REPROJECTION", "OFF") != b"ON":
        raise TransformError(
            "Full reprojection failed. To enable partial reprojection set OGR_ENABLE_PARTIAL_REPROJECTION=True"
        )
    else:
        out_geom = _geometry.GeomBuilder().build(dst_ogr_geom)
        _geometry.OGR_G_DestroyGeometry(dst_ogr_geom)

    if src_ogr_geom != NULL:
        _geometry.OGR_G_DestroyGeometry(src_ogr_geom)

    return out_geom


def _transform_geom(src, dst, geom, antimeridian_cutting, antimeridian_offset, precision):
    """Return transformed geometries.

    """
    cdef char **options = NULL
    cdef void *transform = NULL
    cdef OGRGeometryFactory *factory = NULL

    if not all([src, dst]):
        raise RuntimeError("Must provide a source and destination CRS.")

    transform = OCTNewCoordinateTransformation(
        <OGRSpatialReferenceH>((<CRS>src)._osr),
        <OGRSpatialReferenceH>((<CRS>dst)._osr)
    )

    # Transform options.
    options = _csl.CSLSetNameValue(
        options,
        "DATELINEOFFSET",
        str(antimeridian_offset).encode('utf-8')
    )

    if antimeridian_cutting:
        options = _csl.CSLSetNameValue(options, "WRAPDATELINE", "YES")

    factory = new OGRGeometryFactory()

    if isinstance(geom, Geometry):
        out_geom = recursive_round(
            _transform_single_geom(geom, factory, transform, options), precision)
    else:
        out_geom = [
            recursive_round(
                _transform_single_geom(single_geom, factory, transform, options),
                precision,
            )
            for single_geom in geom
        ]

    OCTDestroyCoordinateTransformation(transform)

    if options != NULL:
        _csl.CSLDestroy(options)

    return out_geom


def recursive_round(obj, precision):
    """Recursively round coordinates."""
    if precision < 0:
        return obj
    if getattr(obj, 'geometries', None):
        return Geometry(geometries=[recursive_round(part, precision) for part in obj.geometries])
    elif getattr(obj, 'coordinates', None):
        return Geometry(coordinates=[recursive_round(part, precision) for part in obj.coordinates])
    if isinstance(obj, (int, float)):
        return round(obj, precision)
    else:
        return [recursive_round(part, precision) for part in obj]

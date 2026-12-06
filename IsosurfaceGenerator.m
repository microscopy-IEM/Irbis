classdef (Sealed) IsosurfaceGenerator < handle
%DOC_PAGE surfaceGeneration; Title: Surface generation parameters; 
% Description: This page describes the surface reconstruction workflow and 3D surface reconstruction parameters used by `IsosurfaceGenerator`.
%
%DOC_SECTION overview; Title: Reconstruction workflow
% Description: `IsosurfaceGenerator` converts a selected image channel from planes data into one or more 3D mesh objects. 
% The workflow first loads voxel spacing metadata and selected reconstruction settings, checks whether the selected threshold is high enough (threshold resulting in more than 10% of voxels being marked as foreground is reported to the user), and then reconstructs the requested time points. 
% For each time point, the image stack is resampled, padded, converted into an isosurface mesh, scaled back into physical coordinates, split into connected mesh components, optionally simplified and smoothed, and stored in the model table.
%
%DOC_SECTION reasoning; Title: Reconstruction reasoning
% Description: The reconstruction is based on a fixed intensity threshold. 
% Resampling is applied before 3D reconstruction so the mesh can be generated with a chosen detail level and with corrected XY/Z sampling. 
% Padding prevents open surfaces or edge artifacts when signal touches image borders. 
% Connected-face clustering separates disconnected meshes into individual objects. 
% Mesh simplification reduces output size after vertices have been scaled into physical units, while optional smoothing can reduce surface noise when the raw mesh is too jagged.

    properties
        channel = 1                     % image channel used for reconstruction
        thresholds = 6000                % intensity threshold(s) used for isosurface extraction
        minVertexNum = 8                 % minimum number of vertices required to keep a reconstructed object
        scaleFactor = 1                  % XY resizing factor used before isosurface extraction (scaleFactor = 1 means no resizing, scaleFactor = 0.5 means halving the number of pixels in XY, etc.)
        zScaleFactor = 1                 % additional Z resizing factor used before isosurface extraction (zScaleFactor = 1 means that the Z step is rescaled to match the XY step)
        bleachCompensation = 0           % threshold correction used for bleaching compensation

        % simplify: https://www.mathworks.com/help/lidar/ref/surfacemesh.simplify.html
        simplificationOn = true                  % enable mesh simplification after surface extraction
        simplificationMethod = 'quadric-decimation';    % method used for simplification (quadric decimation is a method that can yield irregular vertex distribution but preserves overall shape)
        simplificationTargetReduction = 0.2;           % target reduction factor for simplification (e.g. 0.2 means reducing to 20% of original vertices)
        simplificationMaxError = inf;                  % maximum allowed error for simplification (set to inf to ignore error constraint)
        simplificationBoundaryWeight = 1;              % weight for preserving boundary edges during simplification

        % smoothSurfaceMesh: https://www.mathworks.com/help/lidar/ref/smoothsurfacemesh.html
        smoothingOn = false                  % enable mesh smoothing after surface extraction
        smoothingIterations = 2              % number of surface smoothing iterations
        smoothingMethod = 'Taubin'              % method used for smoothing (Taubin is a method that should not cause shrinkage)
        smoothingScaleFactorPositive = 0.5      % default value for the first Taubin filter scale factor
        smoothingScaleFactorNegative = -0.53    % default value for the second Taubin filter scale factor

        timePoints

        warningLimit = 10   % min percentage of voxels with value above threshold to issue a warning

        padSize = 1 % number of pixels to pad on each side
        
        
        XYstep 
        Zstep 
    end


    properties (Constant)
        % list of properties that are not reconstruction parameters and should not be included in the output of getDefaultParameters
        propertiesToExclude = {'timePoints', 'warningLimit', 'padSize', 'XYstep', 'Zstep', 'propertiesToExclude'}
    end




    methods
        function obj = IsosurfaceGenerator()
            % Construct generator - should be empty so that we can call static getDefaultParameters without problem 
            % (not sure if it would be problematic, though)
        end



        function loadMetadata(obj, XYstep, Zstep)
            % Load voxel step metadata from the image stack for accurate scaling.

            arguments
                obj
                XYstep
                Zstep
            end

            obj.XYstep = XYstep;
            obj.Zstep = Zstep;
        end



        function readParametersFromComponent(obj, UIComponent)
            % Synchronize generator settings with the provided UI component state.

            arguments
                obj
                UIComponent
            end
            
            obj.channel = UIComponent.channel;
            % TO OPTIMIZE - timePoints is not really a parameter - could be somewhere else
            obj.timePoints = UIComponent.timePoints;
            obj.thresholds = UIComponent.threshold;
            obj.scaleFactor = double(UIComponent.scaleFactor);
            obj.zScaleFactor = double(UIComponent.zScaleFactor);
            obj.bleachCompensation = UIComponent.bleachCompensation;

            obj.simplificationOn = UIComponent.simplificationOn;
            obj.smoothingOn = UIComponent.smoothingOn;

            % SK bug fix 20261202
            obj.simplificationTargetReduction = UIComponent.simplificationTargetReduction;
        end



        function checkForLowThreshold(obj, zstack, fig)
            % Warn the user when the chosen threshold risks generating excessive voxels.
            
            arguments
                obj
                zstack
                fig
            end

            % Evaluate selected threshold to prevent CPU/memory overload
            problematicTimePoints = [];
            for tp = obj.timePoints
                im = zstack(:,:,:, tp, obj.channel);
                isoThres = obj.thresholds(tp);
                BW = im > isoThres;

                % im(~BW) = NaN;

                selectedVol = sum(BW,"all");
                nCreatedObjects = numel(BW);
                perc = selectedVol/nCreatedObjects*100;
                clear BW

                if perc > obj.warningLimit
                    problematicTimePoints = [problematicTimePoints, tp];
                end
            end

            if ~isempty(problematicTimePoints)
                disp(['Warning: Low threshold level may cause memory overload at time points: ' num2str(problematicTimePoints)]);
                selection = uiconfirm(fig, ...
                "The threshold level is low and may cause memory overload. Continue 3D reconstruction?","Low threshold waring", ...
                "Icon","warning");

                if isequal(selection, 'Cancel')
                    % if user decides to cancel, throw an exception that will have to be caught by upstream processing
                    ME = MException("UserAbort:escapedLowThreshold", "User aborted processing after low threshold warning");
                    throw(ME);
                end
            end
        end



        function [validTimePoints, timePointsWithInconsistentWinding] = run(obj, zstack, XYstep, Zstep, wb, tableExistChecker, tableSetter)
            % Drive the full reconstruction workflow and return a list of time points for which objects were successfully generated.
            
            arguments
                obj
                zstack
                XYstep
                Zstep
                wb
                tableExistChecker   % handle of function checking existence of table for a given time point, should take time point as argument and return boolean
                tableSetter         % handle of function setting the table for a given time point, should take table and time point as arguments and return nothing
            end
            
            nSteps = 7; % steps for waiting bar
            wb.Value = 1/nSteps;

            obj.loadMetadata(XYstep, Zstep);

            wb.Title = 'Calculating rescaling factors...';
            % [oldXsize, oldYsize, oldZsize] = obj.getOldImageSize(zstack);
            % [newXsize, newYsize, newZsize] = obj.calculateTargetImageSize(oldXsize, oldYsize, oldZsize);
            % [newXstep, newYstep, newZstep] = obj.calculateNewStepSize(oldXsize, oldYsize, oldZsize, newXsize, newYsize, newZsize);

            validTimePoints = [];
            timePointsWithInconsistentWinding = [];

            for tp = obj.timePoints
                disp(newline)
                disp('-------------------------------------------------------------')
                disp('-------------------------------------------------------------')
                disp(['Processing time point ' num2str(tp) '...']);
                % TO OPTIMIZE - using tp directly assumes that timePoints are ordered (does not have to be true for the model for example)
                wb.Title = ['Generating objects for time point ' num2str(tp)];
                im = zstack(:, :, :, tp, obj.channel);
              
                %% Image preprocessing
                wb.Message = 'Preprocessing image...';
                wb.Value = 2/nSteps;
                % preprocessedIm = obj.preprocessImage(im, newXsize, newYsize, newZsize);
                [preprocessedIm,X,Y,Z] = obj.rescaleImage(im,'cubic');
                % [preprocessedIm,X,Y,Z] = obj.rescaleImage(im,'lanczos3');

                %% Isosurface generation
                wb.Message = 'Generating isosurface...';
                wb.Value = 3/nSteps;
                [verts, faces] = obj.generateMesh(tp, preprocessedIm,X,Y,Z);

                if isempty(verts) || isempty(faces)
                    % no reconstruction was done - do not do anything and just go to the next timepoint
                    disp(['no object reconstructed for timepoint ' num2str(tp)])
                    continue
                end
                                          
          
                %% Isosurface simplification
                if obj.simplificationOn             
                    wb.Message = 'Mesh simplification...';
                    wb.Value = 4/nSteps;                    
                    [faces, verts] = reducepatch(faces, verts, obj.simplificationTargetReduction,'fast'); % Used reducepatch insted of simplify - faster and works direclty with faces and verts
                end

                %% create surface mesh object
                fullMesh = surfaceMesh(verts, faces);                                                                      
            
                %% Smoothing
                if obj.smoothingOn
                    wb.Message = 'Smoothing mesh objects...';
                    wb.Value = 5/nSteps;
                    fullMesh = smoothSurfaceMesh(fullMesh, obj.smoothingIterations, 'Method', obj.smoothingMethod, 'ScaleFactor', [obj.smoothingScaleFactorPositive, obj.smoothingScaleFactorNegative]);
                end
                     
                %% Mesh clustering
                wb.Message = 'Separating disconnected objects...';
                wb.Value = 6/nSteps;                                                             
                [faceClusterIdx, nObj] = obj.clusterMeshFaces(fullMesh);    % 260423: Having 'isolateMesh' in process object does not make sense, I already expect this to be done in clusterMeshFaces
               
               
                %% Processing and storing objects

                verts = fullMesh.Vertices;
                faces = fullMesh.Faces;

                wb.Message = 'Processing and storing objects...';
                wb.Value = 7/nSteps;
                T = getBaseStruct('table', 'model', nObj);
                validObjectIdx = 0;
                invalidRowsMask = false(nObj, 1);
                inconsistentWindingMask = false(nObj, 1);
                for objIdx = 1:nObj
                    [T, validObjectIdx, invalidRowsMask, inconsistentWindingMask] = obj.processObject(verts, faces, faceClusterIdx, objIdx, T, validObjectIdx, invalidRowsMask, inconsistentWindingMask);
                end

                if isequal(validObjectIdx, 0)
                    disp(['No valid objects reconstructed for time point ' num2str(tp) ', skipping saving.']);
                    continue
                end

                if any(inconsistentWindingMask)
                    timePointsWithInconsistentWinding = [timePointsWithInconsistentWinding, tp];
                    disp(['Warning: ' num2str(sum(inconsistentWindingMask)) ' out of ' num2str(validObjectIdx) ' objects have inconsistent winding at time point ' num2str(tp) '. These objects may not be suitable for boolean operations.']);
                end

                % remove empty row caused by skipped regions due to low number of vertices
                T(invalidRowsMask, :) = [];

                % to be able to save the table, expose the storeModelTable fcn and pass it as argument
                tableExists = tableExistChecker(tp);
                if tableExists
                    disp(['Overwriting existing model at time point ' num2str(tp)]);
                end
                tableSetter(T, tp);

                validTimePoints = [validTimePoints, tp];
            end
        end

        function [resizedIm,X,Y,Z] = rescaleImage(obj,im,method)
            % Function calculate required size of the image based on the
            % input scale factor, perform the resizing and pad the imae
            % with zeros
            % Functin return the resized image and meshgrid of real world
            % coordinates, to omit the need od shiftinag and rscaing the
            % final mesh
    
            zStep_ = obj.Zstep;
            XYstep_ = obj.XYstep;
            scale =obj.scaleFactor;
            % Zscale = []; % not used
            
            % Fixed values for padding - no need to change
            n = 1;
            padVal = 0;

            origSize    = size(im);
            origSpacing = [XYstep_, XYstep_, zStep_];

            % Resample to isotropic and downscale in step
            realWorldExtent = origSize .* origSpacing; % lengths of axis
            targetVoxelSize = XYstep_ / scale; % We only assume isotropic scaling
            newSize = max(1, round(realWorldExtent / targetVoxelSize));
            
            % Resize image        
            resizedIm = imresize3(im, newSize,  method);
       

            % Crete matlab spatial reference for the  orig and resized image
            % R_orig = imref3d(origSize, dxy, dxy, dz)
            % Assumme origin always at 0,0,0            
            % R_orig = imref3d(origSize, [0 realWorldExtent(2)], [0 realWorldExtent(1)], [0 realWorldExtent(3)])
            % R_new  = imref3d(size(resizedIm), R_orig.XWorldLimits, R_orig.YWorldLimits, R_orig.ZWorldLimits)
            R_new  = imref3d(size(resizedIm), [0 realWorldExtent(2)], [0 realWorldExtent(1)], [0 realWorldExtent(3)]);
            
            % Pad image by n voxels on all sides
            resizedIm = padarray(resizedIm, [n, n, n], padVal, 'both');

            % Updtae world limits by n voxels on both ends of every axis to preserves exact voxel spacing and keep original world coordinates
            R_pad = imref3d(size(resizedIm), ...
                R_new.XWorldLimits + [-n, n] * R_new.PixelExtentInWorldX, ...
                R_new.YWorldLimits + [-n, n] * R_new.PixelExtentInWorldY, ...
                R_new.ZWorldLimits + [-n, n] * R_new.PixelExtentInWorldZ);

          
            % Creat real-world meshgrid for the padded volume alighned to
            % pixel edges (matlab is algne to pixel center on default)
            xVec = R_pad.XWorldLimits(1) + ((1:R_pad.ImageSize(2)) - 0.5) * R_pad.PixelExtentInWorldX;
            yVec = R_pad.YWorldLimits(1) + ((1:R_pad.ImageSize(1)) - 0.5) * R_pad.PixelExtentInWorldY;
            zVec = R_pad.ZWorldLimits(1) + ((1:R_pad.ImageSize(3)) - 0.5) * R_pad.PixelExtentInWorldZ;
            
            % xVec = single(xVec);
            % yVec = single(yVec);
            % zVec = single(zVec);
         
            % [X, Y, Z] = meshgrid(xVec, yVec, zVec);

            % Isosurface accept event 1D vector, no need for large mesh% grid...
            X = single(xVec);
            Y = single(yVec);
            Z = single(zVec);
     
  
        end


        function Mesh = generatePreview(obj, zstack, XYstep, Zstep, timePoint, wb)
            % Drive the full reconstruction workflow and return a list of time points for which objects were successfully generated.
            
            arguments
                obj
                zstack
                XYstep
                Zstep
                timePoint
                wb
            end
            nSteps = 6;
            wb.Value = 1/nSteps;

            obj.loadMetadata(XYstep, Zstep);

            wb.Message = 'Calculating rescaling factors...';
            % [oldXsize, oldYsize, oldZsize] = obj.getOldImageSize(zstack);
            % [newXsize, newYsize, newZsize] = obj.calculateTargetImageSize(oldXsize, oldYsize, oldZsize);
            % [newXstep, newYstep, newZstep] = obj.calculateNewStepSize(oldXsize, oldYsize, oldZsize, newXsize, newYsize, newZsize);

            % TO OPTIMIZE - we might want to provide zstack in different dimension order
            wb.Title = 'Preview: THE OBJECTS WILL NOT BE STORED!';
            % im = zstack(:, :, :, timePoint, obj.channel);

            % Preprocess image: resize, filter, pad
            wb.Message = 'Preprocessing image...';
            wb.Value = 2/nSteps;
            % preprocessedIm = obj.preprocessImage(im, newXsize, newYsize, newZsize);

            [preprocessedIm,X,Y,Z] = obj.rescaleImage(zstack(:, :, :, timePoint, obj.channel),'linear');

            wb.Message = 'Generating preview objects...';
            wb.Value = 3/nSteps;
            % [verts, faces] = obj.generateMesh(timePoint, preprocessedIm);
            [verts, faces] = obj.generateMesh(timePoint, preprocessedIm,X,Y,Z);

            if isempty(verts) || isempty(faces)
                % no reconstruction was done - do not do anything and just go to the next timepoint
                disp(['no object reconstructed for timepoint ' num2str(timePoint)])
                Mesh = {};
                return
            end

            wb.Value = 4/nSteps;
            % verts = obj.rescaleMeshVertices(verts, newXstep, newYstep, newZstep);

            Mesh = surfaceMesh(verts, faces);
            

            % disp(newline)
            % disp('-------------------------------------------------------------')
            % PythonMeshHelper.testMeshValidity(Mesh);
            % disp('-------------------------------------------------------------')
            % disp(newline)
        end



        function [oldXsize, oldYsize, oldZsize] = getOldImageSize(~, im)
            % Report the spatial dimensions of the original volume.
            
            % WTF? Creating an extra function to call the same command three times????
            oldXsize = size(im, 1);
            oldYsize = size(im, 2);
            oldZsize = size(im, 3);
        end



        function [newXsize, newYsize, newZsize] = calculateTargetImageSize(obj, oldXsize, oldYsize, oldZsize)
            % Determine the resampled image size needed to reach the desired scaling.
            
            % Resize factor to increase number of points (especially in z)
            resFactorXY = obj.scaleFactor;
            newXsize = max(1, ceil(oldXsize * resFactorXY));
            newYsize = max(1, ceil(oldYsize * resFactorXY));

            zRatio = round(obj.Zstep / obj.XYstep, 1);
            resFactorZ = zRatio * obj.scaleFactor * obj.zScaleFactor;
            % TO DISCUSS - the outcome is not isotropic, which might be problematic for example for gaussian blurring
            newZsize = max(1, round(oldZsize * resFactorZ));
        end



        function [newXstep, newYstep, newZstep] = calculateNewStepSize(obj, oldXsize, oldYsize, oldZsize, newXsize, newYsize, newZsize)
            % Compute the physical spacing of the resampled volume along each axis.
            
            % x and y kept separately because the rounding error might vary the step size a bit
            newXstep = (oldXsize * obj.XYstep) / newXsize;
            newYstep = (oldYsize * obj.XYstep) / newYsize;
            newZstep = (oldZsize * obj.Zstep) / newZsize;
        end



        function preprocessedImage = preprocessImage(obj, im, newXsize, newYsize, newZsize)
            % Resize, optionally filter, and pad the input image before meshing.
            
            resizedIm = obj.resizeImage(im, newXsize, newYsize, newZsize);          
            preprocessedImage = obj.padImageBorders(resizedIm);
        end



        function resizedIm = resizeImage(~, im, newXsize, newYsize, newZsize)
            % Generate a cubic-interpolated volume matching the target voxel grid.
            
            if newZsize == 1
                % This should be the case for 2D images
                resizedIm = imresize(im, [newXsize, newYsize], 'method', 'cubic');
            else
                % For 3D resizing, use imresize3 with cubic interpolation.
                resizedIm = imresize3(im, [newXsize, newYsize, newZsize], 'method', 'cubic');
            end
            
            % used in the past:
            % im = imresize3(im,[newXsize,newYsize,newZsize],'method','linear');
        end



        function paddedIm = padImageBorders(obj, im)
            % Extend the volume borders to avoid boundary artifacts during meshing.
            
            % Pad image borders to avoid artifacts at the edges during isosurface generation
            paddedIm = padarray(im, [obj.padSize, obj.padSize, obj.padSize], 0, 'both');
        end



        function [verts, faces] = generateMesh(obj, tp, im, X,Y,Z)
            % Extract vertices and faces for the current time point.
                        
            isoThres = obj.thresholds(tp);
            % MarchingCubeFcn = @extractIsosurface;  % fast but produces edges longer than sqrt(3)
            % MarchingCubeFcn = @isosurface; % defaul matlab function, reliable but slow                      
            % MarchingCubeFcn = @isosurfaceBlocked; % faster and memory efficient without issues oe extractIsosurface fcn
            MarchingCubeFcn = @isosurfaceBlockedScaled; % blocked version working direclty in real world coordiantes - no need to rescale mesh
                                               
            % TO OPTIMIZE - redo the class to allow parallel run         

            % before = memory;                    
            % tic 
            [faces, verts] =  MarchingCubeFcn(X,Y,Z,im,isoThres);
         
            % after = memory;
            % disp(['Mesh generation took: ' num2str(toc) ' s using ' func2str(MarchingCubeFcn)])

            % deltaMB = (after.MemUsedMATLAB - before.MemUsedMATLAB) / 1e6;
            % fprintf('Isosurface generation memory used: %.2f MB\n', deltaMB);

        end


        function verts = rescaleMeshVertices(obj, verts, newXstep, newYstep, newZstep)
            % Convert padded, resampled vertex coordinates back to original spacing.
            
            verts = verts - obj.padSize;

            % Revert the upscaling
            verts(:,1) = verts(:,1).*newXstep;
            verts(:,2) = verts(:,2).*newYstep;
            verts(:,3) = verts(:,3).*newZstep;
        end



        function [clusterIdx, nObj] = clusterMeshFaces(~, fullMesh)
            % Group connected faces into individual objects and report their count.
            
            % fullMesh = surfaceMesh(vertices, faces); % No need to rebuild the mesh again here...
            % TO OPTIMIZE - this could probably be replaced with something faster
            [clusterIdx, clusterNumFaces, ~] = clusterConnectedFaces(fullMesh);                   
            nObj = numel(clusterNumFaces);
        end



        function [T, validObjectIdx, invalidRowsMask, inconsistentWindingMask] = processObject(obj, allVerts, allFaces, faceClusterIdx, objIdx, T, validObjectIdx, invalidRowsMask, inconsistentWindingMask)
            % Isolate a mesh chunk, validate it, and store it into the results table.
            
            singleObjMesh = obj.isolateMesh(allVerts, allFaces, faceClusterIdx, objIdx);
            % simplify(singleObjMesh);

            nVerts = size(singleObjMesh.Vertices, 1);
            if nVerts >= max(obj.minVertexNum, 4)   % 260424: we deprecated minVertexNum from the component
                validObjectIdx = validObjectIdx + 1; 
                
                T.Properties.RowNames{objIdx} = num2str(validObjectIdx);  

                T{objIdx, 'groupId'} = GroupIdHandler.getUntracked();   % this returns equivalent of 0 that is matching with the groupId type
                % the reason why I am not just assigning 0 is because we might want to change the default value in the future - this requires less rewriting                
                T{objIdx, 'positionShift'} = {[0,0,0]};
                T{objIdx, 'color'} = {rand(1,3)};

                if nVerts > 1000
                    % disp(newline)
                    % disp('-------------------------------------------------------------')
                    % disp(['Object ' num2str(validObjectIdx) ' with ' num2str(nVerts) ' vertices processed.']);
                    % PythonMeshHelper.testMeshValidity(singleObjMesh);
                    % disp('-------------------------------------------------------------')
                    % disp(newline)

                    [singleObjMesh, isWindingConsistent] = PythonMeshHelper.repairMesh(singleObjMesh);   
                    inconsistentWindingMask(objIdx) = ~isWindingConsistent;
                end

                T{objIdx, 'Mesh'} = {singleObjMesh};
            else
                invalidRowsMask(objIdx) = true;    
            end
        end



        function singleObjMesh = isolateMesh(~, allVerts, allFaces, faceClusterIdx, objIdx)
            % Extract a standalone surfaceMesh instance for a single clustered object.
            
            % this is faster approach to using allVerts in the mesh and then applying removeVertices
            used = false(size(allVerts, 1), 1);
            usedFaces = allFaces(faceClusterIdx==objIdx,:);
            used(usedFaces(:)) = true;                 % mark vertices referenced by any face

            oldToNew = zeros(size(allVerts,1), 1);
            oldToNew(used) = 1:nnz(used);      % mapping: old index -> compact new index

            usedVertices = allVerts(used, :);                   % compacted vertices
            usedFaces = reshape(oldToNew(usedFaces(:)), size(usedFaces));   % remap faces (same shape as F)

            singleObjMesh = surfaceMesh(usedVertices, usedFaces);
        end



        function singleObjMesh = isolateMeshOld(~, verts, faces, faceClusterIdx, objIdx)
            % This is the original, slower approach to extract a standalone mesh for a single object.
            % It seems to give the same result as isolateMesh, but is much less efficient.
            idx = 1:size(verts,1);
            firstFaces = faces(faceClusterIdx==objIdx,:);
            idx(unique(firstFaces))=[];
            singleObjMesh = surfaceMesh(verts,firstFaces);
            removeVertices(singleObjMesh,idx)
        end



        function parameters = getParameters(obj, currentTimePoint)
            % Return the current reconstruction parameters as a structure.
            warning('off','all')
            parameters = struct(obj);
            warning('on','all')
            parameters = rmfield(parameters, IsosurfaceGenerator.propertiesToExclude);

            % Threshold is timepoint-specific, so we need to get it separately
            parameters.threshold = obj.thresholds(currentTimePoint);
        end



        function setParameters(obj, parameters)
            % Update the generator's properties based on the provided structure.
            % warning('off','all')
            fields = fieldnames(parameters);
            for i = 1:numel(fields)
                fieldName = fields{i};
                if isprop(obj, fieldName)
                    obj.(fieldName) = parameters.(fieldName);
                end
            end
            % warning('on','all')
        end
    end



    methods (Static)
        function parameters = getDefaultParameters()
            % Provide a structure of default settings for the reconstruction.
            % We export all parameters that are not in the propertiesToExclude list
            warning('off','all')
            parameters = struct(IsosurfaceGenerator);
            parameters = rmfield(parameters, IsosurfaceGenerator.propertiesToExclude);
            warning('on','all')

            % mc = metaclass(IsosurfaceGenerator);
            % parameters = struct();

            % for i = 1:numel(mc.PropertyList)
            %     prop = mc.PropertyList(i);

            %     if strcmp(prop.GetAccess, 'public') && ~prop.Hidden && ~prop.Dependent
            %         name = prop.Name;
            %         parameters.(name) = IsosurfaceGenerator.(name);
            %     end
            % end
        end
    end
end

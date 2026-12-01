   function [F, V] = isosurfaceBlocked(vol, isovalue, blockSize)
        % isosurface in overlapping 3D blocks for faster run
        % works exactly like isosurface function (optionally the block
        % sizse can be defined)

        % Returnes F as 32bit and V a single
                
        % Exmaples:
        %   [F, V] = extractIsosurfaceBlocked(vol, isovalue)
        %   [F, V] = extractIsosurfaceBlocked(vol, isovalue, [128 128 128])
        
        % Notes: 
        % block size [32 32 16]  seems to be best
        % preallocation pf verices and faces as cell array works
        % surprisingly well
        % preallocation of overlapping blocks and run usin parfor did not
        % make difference, this code seems to work well
        
            arguments
                vol {mustBeNumeric}
                isovalue (1,1) double
                blockSize (1,3) double {mustBeInteger, mustBeGreaterThanOrEqual(blockSize, 4)} = [32 32 16]                
            end

            % whos vol isovalue
            % isovalue = uint16(isovalue);
        
            sz = size(vol);
            % step - one pixe/voxel overlap
            step = blockSize - 1; 
        
            nY = numel(1 : step(1) : (sz(1) - 1));
            nX = numel(1 : step(2) : (sz(2) - 1));
            nZ = numel(1 : step(3) : (sz(3) - 1));
            Fcells = cell(nY * nX * nZ, 1);
            Vcells = cell(nY * nX * nZ, 1);
        
            idx = 0;
            % Needs to be tested in input volume had diiferent format (double vs uint)
            vertOffset = uint32(0);
        
            % Loop over z firts
            for z1 = 1 : step(3) : (sz(3) - 1)
                z2 = min(z1 + step(3), sz(3));
                
                % Loop over x
                for x1 = 1 : step(2) : (sz(2) - 1)
                    x2 = min(x1 + step(2), sz(2));

                    % Loop over y
                    for y1 = 1 : step(1) : (sz(1) - 1)
                        y2 = min(y1 + step(1), sz(1));
        
                        block = vol(y1:y2, x1:x2, z1:z2);
        
                        % Skip blocks witho no pixels above isovalue (background)
                        % if double(min(block(:))) > isovalue || double(max(block(:))) < isovalue
                        %     continue;
                        % end

                        if min(block(:)) > isovalue || max(block(:)) < isovalue
                            continue;
                        end
 
                        [f, v] = isosurface(block, isovalue);
                        % [f, v] = extractIsosurface(block, isovalue);
                        % skip if no mesh crated
                        if isempty(f)
                            continue;
                        end
        
                        % Shift local (X=col, Y=row, Z=slice) to global volume coordinates
                        % v(:, 1) = v(:, 1) + single(x1 - 1);
                        % v(:, 2) = v(:, 2) + single(y1 - 1);
                        % v(:, 3) = v(:, 3) + single(z1 - 1);

                        v(:, 1) = v(:, 1) + x1 - 1;
                        v(:, 2) = v(:, 2) + y1 - 1;
                        v(:, 3) = v(:, 3) + z1 - 1;
        
                        idx = idx + 1;
                        Fcells{idx} = uint32(f) + vertOffset;
                        Vcells{idx} = v;
                        vertOffset = vertOffset + uint32(size(v, 1));
                    end
                end
            end
            
        
            % returnb if nom mesh created
            if idx == 0
                F = zeros(0, 3, 'uint32');
                V = zeros(0, 3, 'single');
                return;
            end
        
            F = vertcat(Fcells{1:idx});
            V = vertcat(Vcells{1:idx});
        
            % Combine meshes of indovidual 3D blocks toghether
            [V, ~, ic] = unique(V, 'rows', 'stable');
            F = reshape(uint32(ic(F)), size(F));

           
        end